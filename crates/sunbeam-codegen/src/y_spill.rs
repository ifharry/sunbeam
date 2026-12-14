//! Automatic Y-register spilling pass for very large functions (`total_y > 850`).
//!
//! OTP's BEAM loader (`beam_load.c`) enforces a hard limit of 1,023 Y registers
//! (`MAX_REG = 1024`) per function. Single-file esbuild bundles (e.g. Better Auth,
//! Drizzle, large Cloudflare Workers) routinely have 2,000–5,000 top-level bindings
//! in `__fn_0_init`.
//!
//! When a function's `max_y_slots > MAX_DIRECT_Y` (`850`), this pass keeps Y slots
//! `0..849` as direct native BEAM Y registers and transparently spills slots `>= 850`
//! into a private per-call ETS table (`sunbeam_rt:spill_new/0`, `spill_get/2`,
//! `spill_put/3`, `spill_free/1`) stored in `y(850)`.
//!
//! Functions with `<= 850` Y slots skip this pass completely (zero overhead).

use std::collections::{BTreeSet, HashMap};

use sunbeam_beam::{HeapNeed, Instruction, Mfa, Operand, Reg};

/// Maximum direct BEAM Y register index (`0..849`).
pub(crate) const MAX_DIRECT_Y: u32 = 850;
/// Fixed Y register holding the private ETS spill table.
pub(crate) const Y_SPILL_TAB: u32 = 850;
/// Scratch Y register for a spilled destination (and return value across `spill_free/1`).
const Y_DST_TMP: u32 = 851;
/// Base of 32 scratch Y registers (`852..883`) for saving live X registers across spill calls.
const Y_SAVE_BASE: u32 = 852;
const MAX_SAVED_X: u32 = 32;
/// Base of 128 scratch Y registers (`884..1011`) for materializing spilled source operands.
const Y_TMP_BASE: u32 = 884;
/// Total real BEAM Y registers allocated for spilled functions (`< 1023` OTP hard limit).
pub(crate) const REAL_FRAME_Y: u32 = 1012;

fn is_spilled_y(y: u32) -> bool {
    y >= MAX_DIRECT_Y
}

fn collect_spilled_op(op: &Operand, out: &mut Vec<u32>) {
    if let Operand::Y(y) = *op {
        if is_spilled_y(y) && !out.contains(&y) {
            out.push(y);
        }
    }
}

fn rewrite_op(op: &mut Operand, map: &HashMap<u32, u32>) {
    if let Operand::Y(y) = *op {
        if let Some(&tmp_y) = map.get(&y) {
            *op = Operand::Y(tmp_y);
        }
    }
}

/// Inspects an instruction for spilled source `Operand::Y(k)` and spilled destination `Reg::Y(k)`.
fn inspect_spilled(instr: &Instruction) -> (Vec<u32>, Vec<u32>) {
    let mut srcs = Vec::new();
    let mut dsts = Vec::new();

    let mut add_dst = |r: Reg| {
        if let Reg::Y(y) = r {
            if is_spilled_y(y) && !dsts.contains(&y) {
                dsts.push(y);
            }
        }
    };

    match instr {
        Instruction::Move { src, dst } => {
            collect_spilled_op(src, &mut srcs);
            add_dst(*dst);
        }
        Instruction::Swap { a, b } => {
            if let Reg::Y(y) = *a { if is_spilled_y(y) { srcs.push(y); add_dst(*a); } }
            if let Reg::Y(y) = *b { if is_spilled_y(y) { if !srcs.contains(&y) { srcs.push(y); } add_dst(*b); } }
        }
        Instruction::Bif0 { dst, .. } => add_dst(*dst),
        Instruction::Bif1 { arg, dst, .. } | Instruction::GcBif1 { arg, dst, .. } => {
            collect_spilled_op(arg, &mut srcs);
            add_dst(*dst);
        }
        Instruction::Bif2 { arg1, arg2, dst, .. } | Instruction::GcBif2 { arg1, arg2, dst, .. } => {
            collect_spilled_op(arg1, &mut srcs);
            collect_spilled_op(arg2, &mut srcs);
            add_dst(*dst);
        }
        Instruction::Bif3 { arg1, arg2, arg3, dst, .. } | Instruction::GcBif3 { arg1, arg2, arg3, dst, .. } => {
            collect_spilled_op(arg1, &mut srcs);
            collect_spilled_op(arg2, &mut srcs);
            collect_spilled_op(arg3, &mut srcs);
            add_dst(*dst);
        }
        Instruction::IsLt { a, b, .. }
        | Instruction::IsGe { a, b, .. }
        | Instruction::IsEq { a, b, .. }
        | Instruction::IsNe { a, b, .. }
        | Instruction::IsEqExact { a, b, .. }
        | Instruction::IsNeExact { a, b, .. } => {
            collect_spilled_op(a, &mut srcs);
            collect_spilled_op(b, &mut srcs);
        }
        Instruction::IsInteger { src, .. }
        | Instruction::IsFloat { src, .. }
        | Instruction::IsNumber { src, .. }
        | Instruction::IsAtom { src, .. }
        | Instruction::IsPid { src, .. }
        | Instruction::IsReference { src, .. }
        | Instruction::IsPort { src, .. }
        | Instruction::IsNil { src, .. }
        | Instruction::IsBinary { src, .. }
        | Instruction::IsBitstr { src, .. }
        | Instruction::IsList { src, .. }
        | Instruction::IsNonemptyList { src, .. }
        | Instruction::IsTuple { src, .. }
        | Instruction::IsBoolean { src, .. }
        | Instruction::IsFunction { src, .. }
        | Instruction::IsMap { src, .. }
        | Instruction::TestArity { src, .. }
        | Instruction::IsTaggedTuple { src, .. }
        | Instruction::SelectVal { src, .. }
        | Instruction::SelectTupleArity { src, .. } => {
            collect_spilled_op(src, &mut srcs);
        }
        Instruction::IsFunction2 { src, arity, .. } => {
            collect_spilled_op(src, &mut srcs);
            collect_spilled_op(arity, &mut srcs);
        }
        Instruction::PutTuple2 { dst, elements } => {
            for el in elements {
                collect_spilled_op(el, &mut srcs);
            }
            add_dst(*dst);
        }
        Instruction::GetTupleElement { src, dst, .. }
        | Instruction::GetHd { src, dst }
        | Instruction::GetTl { src, dst } => {
            collect_spilled_op(src, &mut srcs);
            add_dst(*dst);
        }
        Instruction::PutList { head, tail, dst } => {
            collect_spilled_op(head, &mut srcs);
            collect_spilled_op(tail, &mut srcs);
            add_dst(*dst);
        }
        Instruction::GetList { src, head, tail } => {
            collect_spilled_op(src, &mut srcs);
            add_dst(*head);
            add_dst(*tail);
        }
        Instruction::PutMapAssoc { src, dst, pairs, .. }
        | Instruction::PutMapExact { src, dst, pairs, .. } => {
            collect_spilled_op(src, &mut srcs);
            for (k, v) in pairs {
                collect_spilled_op(k, &mut srcs);
                collect_spilled_op(v, &mut srcs);
            }
            add_dst(*dst);
        }
        Instruction::GetMapElements { src, pairs, .. } => {
            collect_spilled_op(src, &mut srcs);
            for (k, d) in pairs {
                collect_spilled_op(k, &mut srcs);
                add_dst(*d);
            }
        }
        Instruction::HasMapFields { src, keys, .. } => {
            collect_spilled_op(src, &mut srcs);
            for k in keys {
                collect_spilled_op(k, &mut srcs);
            }
        }
        Instruction::MakeFun3 { dst, env, .. } => {
            for el in env {
                collect_spilled_op(el, &mut srcs);
            }
            add_dst(*dst);
        }
        _ => {}
    }

    (srcs, dsts)
}

fn rewrite_instr_regs(
    instr: &mut Instruction,
    src_map: &HashMap<u32, u32>,
    dst_map: &HashMap<u32, u32>,
) {
    let rw_dst = |r: &mut Reg| {
        if let Reg::Y(y) = *r {
            if let Some(&tmp_y) = dst_map.get(&y) {
                *r = Reg::Y(tmp_y);
            }
        }
    };

    match instr {
        Instruction::Move { src, dst } => {
            rewrite_op(src, src_map);
            rw_dst(dst);
        }
        Instruction::Swap { a, b } => {
            rw_dst(a);
            rw_dst(b);
        }
        Instruction::Bif0 { dst, .. } => rw_dst(dst),
        Instruction::Bif1 { arg, dst, .. } | Instruction::GcBif1 { arg, dst, .. } => {
            rewrite_op(arg, src_map);
            rw_dst(dst);
        }
        Instruction::Bif2 { arg1, arg2, dst, .. } | Instruction::GcBif2 { arg1, arg2, dst, .. } => {
            rewrite_op(arg1, src_map);
            rewrite_op(arg2, src_map);
            rw_dst(dst);
        }
        Instruction::Bif3 { arg1, arg2, arg3, dst, .. } | Instruction::GcBif3 { arg1, arg2, arg3, dst, .. } => {
            rewrite_op(arg1, src_map);
            rewrite_op(arg2, src_map);
            rewrite_op(arg3, src_map);
            rw_dst(dst);
        }
        Instruction::IsLt { a, b, .. }
        | Instruction::IsGe { a, b, .. }
        | Instruction::IsEq { a, b, .. }
        | Instruction::IsNe { a, b, .. }
        | Instruction::IsEqExact { a, b, .. }
        | Instruction::IsNeExact { a, b, .. } => {
            rewrite_op(a, src_map);
            rewrite_op(b, src_map);
        }
        Instruction::IsInteger { src, .. }
        | Instruction::IsFloat { src, .. }
        | Instruction::IsNumber { src, .. }
        | Instruction::IsAtom { src, .. }
        | Instruction::IsPid { src, .. }
        | Instruction::IsReference { src, .. }
        | Instruction::IsPort { src, .. }
        | Instruction::IsNil { src, .. }
        | Instruction::IsBinary { src, .. }
        | Instruction::IsBitstr { src, .. }
        | Instruction::IsList { src, .. }
        | Instruction::IsNonemptyList { src, .. }
        | Instruction::IsTuple { src, .. }
        | Instruction::IsBoolean { src, .. }
        | Instruction::IsFunction { src, .. }
        | Instruction::IsMap { src, .. }
        | Instruction::TestArity { src, .. }
        | Instruction::IsTaggedTuple { src, .. }
        | Instruction::SelectVal { src, .. }
        | Instruction::SelectTupleArity { src, .. } => {
            rewrite_op(src, src_map);
        }
        Instruction::IsFunction2 { src, arity, .. } => {
            rewrite_op(src, src_map);
            rewrite_op(arity, src_map);
        }
        Instruction::PutTuple2 { dst, elements } => {
            for el in elements {
                rewrite_op(el, src_map);
            }
            rw_dst(dst);
        }
        Instruction::GetTupleElement { src, dst, .. }
        | Instruction::GetHd { src, dst }
        | Instruction::GetTl { src, dst } => {
            rewrite_op(src, src_map);
            rw_dst(dst);
        }
        Instruction::PutList { head, tail, dst } => {
            rewrite_op(head, src_map);
            rewrite_op(tail, src_map);
            rw_dst(dst);
        }
        Instruction::GetList { src, head, tail } => {
            rewrite_op(src, src_map);
            rw_dst(head);
            rw_dst(tail);
        }
        Instruction::PutMapAssoc { src, dst, pairs, .. }
        | Instruction::PutMapExact { src, dst, pairs, .. } => {
            rewrite_op(src, src_map);
            for (k, v) in pairs {
                rewrite_op(k, src_map);
                rewrite_op(v, src_map);
            }
            rw_dst(dst);
        }
        Instruction::GetMapElements { src, pairs, .. } => {
            rewrite_op(src, src_map);
            for (k, d) in pairs {
                rewrite_op(k, src_map);
                rw_dst(d);
            }
        }
        Instruction::HasMapFields { src, keys, .. } => {
            rewrite_op(src, src_map);
            for k in keys {
                rewrite_op(k, src_map);
            }
        }
        Instruction::MakeFun3 { dst, env, .. } => {
            for el in env {
                rewrite_op(el, src_map);
            }
            rw_dst(dst);
        }
        _ => {}
    }
}

/// Computes which X registers are definitely initialized BEFORE each instruction via
/// forward intersection dataflow (strictly safe for OTP 29 `beam_validator`).
fn compute_initialized_x_before(body: &[Instruction]) -> Vec<BTreeSet<u32>> {
    let n = body.len();
    let mut label_to_idx: HashMap<u32, usize> = HashMap::new();
    for (i, instr) in body.iter().enumerate() {
        if let Instruction::Label(l) = *instr {
            label_to_idx.insert(l, i);
        }
    }

    let mut in_sets: Vec<Option<BTreeSet<u32>>> = vec![None; n];
    if n > 0 {
        // After prologue + spill_new, x0 is initialized (from spill_new -> move x0, y(850)).
        let mut init = BTreeSet::new();
        init.insert(0);
        in_sets[0] = Some(init);
    }

    let mut worklist: Vec<usize> = if n > 0 { vec![0] } else { vec![] };

    let transfer = |instr: &Instruction, cur: &BTreeSet<u32>| -> BTreeSet<u32> {
        let mut next = cur.clone();
        match instr {
            Instruction::Call { .. }
            | Instruction::CallExt { .. }
            | Instruction::Apply(_)
            | Instruction::Send => {
                next.clear();
                next.insert(0);
            }
            Instruction::TryCase { .. } => {
                next.clear();
                next.insert(0);
                next.insert(1);
                next.insert(2);
            }
            Instruction::CatchEnd { .. } => {
                next.clear();
                next.insert(0);
            }
            Instruction::Move { dst: Reg::X(r), .. }
            | Instruction::Bif0 { dst: Reg::X(r), .. }
            | Instruction::Bif1 { dst: Reg::X(r), .. }
            | Instruction::Bif2 { dst: Reg::X(r), .. }
            | Instruction::Bif3 { dst: Reg::X(r), .. }
            | Instruction::GcBif1 { dst: Reg::X(r), .. }
            | Instruction::GcBif2 { dst: Reg::X(r), .. }
            | Instruction::GcBif3 { dst: Reg::X(r), .. }
            | Instruction::PutTuple2 { dst: Reg::X(r), .. }
            | Instruction::GetTupleElement { dst: Reg::X(r), .. }
            | Instruction::PutList { dst: Reg::X(r), .. }
            | Instruction::GetHd { dst: Reg::X(r), .. }
            | Instruction::GetTl { dst: Reg::X(r), .. }
            | Instruction::PutMapAssoc { dst: Reg::X(r), .. }
            | Instruction::PutMapExact { dst: Reg::X(r), .. }
            | Instruction::MakeFun3 { dst: Reg::X(r), .. } => {
                next.insert(*r);
            }
            Instruction::GetList { head, tail, .. } => {
                if let Reg::X(r) = *head { next.insert(r); }
                if let Reg::X(r) = *tail { next.insert(r); }
            }
            Instruction::GetMapElements { pairs, .. } => {
                for (_, d) in pairs {
                    if let Reg::X(r) = *d { next.insert(r); }
                }
            }
            _ => {}
        }
        next
    };

    let propagate = |target: usize, incoming: &BTreeSet<u32>, in_sets: &mut Vec<Option<BTreeSet<u32>>>, wl: &mut Vec<usize>| {
        if target >= n {
            return;
        }
        match &mut in_sets[target] {
            None => {
                in_sets[target] = Some(incoming.clone());
                wl.push(target);
            }
            Some(existing) => {
                let before_len = existing.len();
                existing.retain(|r| incoming.contains(r));
                if existing.len() != before_len {
                    wl.push(target);
                }
            }
        }
    };

    while let Some(i) = worklist.pop() {
        let Some(cur) = in_sets[i].clone() else { continue };
        let out = transfer(&body[i], &cur);

        let mut fallthrough = true;
        let mut branch_labels: Vec<u32> = Vec::new();
        match &body[i] {
            Instruction::Jump(l) => {
                fallthrough = false;
                branch_labels.push(*l);
            }
            Instruction::Return
            | Instruction::CallLast { .. }
            | Instruction::CallOnly { .. }
            | Instruction::CallExtLast { .. }
            | Instruction::CallExtOnly { .. }
            | Instruction::ApplyLast { .. }
            | Instruction::RawRaise => {
                fallthrough = false;
            }
            Instruction::Try { fail, .. } | Instruction::Catch { fail, .. } => {
                if *fail != 0 {
                    // Catch/try handlers start with empty X set (TryCase populates x0..x2).
                    if let Some(&t) = label_to_idx.get(fail) {
                        propagate(t, &BTreeSet::new(), &mut in_sets, &mut worklist);
                    }
                }
            }
            Instruction::SelectVal { fail, pairs, .. } => {
                fallthrough = false;
                if *fail != 0 { branch_labels.push(*fail); }
                for (_, l) in pairs { branch_labels.push(*l); }
            }
            Instruction::SelectTupleArity { fail, pairs, .. } => {
                fallthrough = false;
                if *fail != 0 { branch_labels.push(*fail); }
                for (_, l) in pairs { branch_labels.push(*l); }
            }
            Instruction::IsLt { fail, .. }
            | Instruction::IsGe { fail, .. }
            | Instruction::IsEq { fail, .. }
            | Instruction::IsNe { fail, .. }
            | Instruction::IsEqExact { fail, .. }
            | Instruction::IsNeExact { fail, .. }
            | Instruction::IsInteger { fail, .. }
            | Instruction::IsFloat { fail, .. }
            | Instruction::IsNumber { fail, .. }
            | Instruction::IsAtom { fail, .. }
            | Instruction::IsPid { fail, .. }
            | Instruction::IsReference { fail, .. }
            | Instruction::IsPort { fail, .. }
            | Instruction::IsNil { fail, .. }
            | Instruction::IsBinary { fail, .. }
            | Instruction::IsBitstr { fail, .. }
            | Instruction::IsList { fail, .. }
            | Instruction::IsNonemptyList { fail, .. }
            | Instruction::IsTuple { fail, .. }
            | Instruction::IsBoolean { fail, .. }
            | Instruction::IsFunction { fail, .. }
            | Instruction::IsFunction2 { fail, .. }
            | Instruction::IsMap { fail, .. }
            | Instruction::TestArity { fail, .. }
            | Instruction::IsTaggedTuple { fail, .. }
            | Instruction::GetMapElements { fail, .. }
            | Instruction::HasMapFields { fail, .. }
            | Instruction::Bif1 { fail, .. }
            | Instruction::Bif2 { fail, .. }
            | Instruction::Bif3 { fail, .. }
            | Instruction::GcBif1 { fail, .. }
            | Instruction::GcBif2 { fail, .. }
            | Instruction::GcBif3 { fail, .. }
            | Instruction::PutMapAssoc { fail, .. }
            | Instruction::PutMapExact { fail, .. } => {
                if *fail != 0 {
                    branch_labels.push(*fail);
                }
            }
            _ => {}
        }

        if fallthrough && i + 1 < n {
            propagate(i + 1, &out, &mut in_sets, &mut worklist);
        }
        for lbl in branch_labels {
            if let Some(&t) = label_to_idx.get(&lbl) {
                propagate(t, &cur, &mut in_sets, &mut worklist);
            }
        }
    }

    in_sets.into_iter().map(|s| s.unwrap_or_default()).collect()
}

/// Rewrites `body` so no instruction references `Y(k >= MAX_DIRECT_Y)` and replaces
/// `Deallocate(placeholder)` with `spill_free(y(Y_SPILL_TAB))` + `Deallocate(REAL_FRAME_Y)`.
pub(crate) fn rewrite_body_with_spills(
    body: Vec<Instruction>,
    dealloc_placeholder: u32,
) -> Vec<Instruction> {
    let init_x_before = compute_initialized_x_before(&body);
    let mut out = Vec::with_capacity(body.len() + 256);

    for (idx, mut instr) in body.into_iter().enumerate() {
        if let Instruction::Deallocate(n) = instr {
            if n == dealloc_placeholder {
                // Preserve return value in x0 while freeing private ETS spill table!
                out.push(Instruction::Move { src: Operand::X(0), dst: Reg::Y(Y_DST_TMP) });
                out.push(Instruction::Move { src: Operand::Y(Y_SPILL_TAB), dst: Reg::X(0) });
                out.push(Instruction::CallExt { arity: 1, mfa: Mfa::new("sunbeam_rt", "spill_free", 1) });
                out.push(Instruction::Move { src: Operand::Y(Y_DST_TMP), dst: Reg::X(0) });
                out.push(Instruction::Deallocate(REAL_FRAME_Y));
                continue;
            }
        }

        let (srcs, dsts) = inspect_spilled(&instr);
        if srcs.is_empty() && dsts.is_empty() {
            out.push(instr);
            continue;
        }

        let live_x: Vec<u32> = init_x_before[idx]
            .iter()
            .copied()
            .filter(|&r| r < MAX_SAVED_X)
            .collect();

        // Large `PutTuple2` with >120 spilled source operands (e.g. giant module closure env
        // in SvelteKit/Better-Auth): build list in reverse using 1 scratch Y reg + `erlang:list_to_tuple/1`
        // so we NEVER exceed OTP's 1,023 Y-register limit regardless of tuple arity!
        if srcs.len() > 120 {
            if let Instruction::PutTuple2 { dst, elements } = instr {
                for (si, &xr) in live_x.iter().enumerate() {
                    out.push(Instruction::Move {
                        src: Operand::X(xr),
                        dst: Reg::Y(Y_SAVE_BASE + si as u32),
                    });
                }
                let x_save_map: HashMap<u32, u32> = live_x
                    .iter()
                    .enumerate()
                    .map(|(si, &xr)| (xr, Y_SAVE_BASE + si as u32))
                    .collect();
                out.push(Instruction::Move { src: Operand::Nil, dst: Reg::Y(Y_TMP_BASE) });
                for el in elements.into_iter().rev() {
                    match el {
                        Operand::Y(sy) if is_spilled_y(sy) => {
                            out.push(Instruction::Move { src: Operand::Y(Y_SPILL_TAB), dst: Reg::X(0) });
                            out.push(Instruction::Move { src: Operand::Int(sy as i64), dst: Reg::X(1) });
                            out.push(Instruction::CallExt { arity: 2, mfa: Mfa::new("sunbeam_rt", "spill_get", 2) });
                        }
                        Operand::X(xr) => {
                            let saved_y = x_save_map[&xr];
                            out.push(Instruction::Move { src: Operand::Y(saved_y), dst: Reg::X(0) });
                        }
                        other => {
                            out.push(Instruction::Move { src: other, dst: Reg::X(0) });
                        }
                    }
                    out.push(Instruction::TestHeap { heap_need: HeapNeed::Words(2), live: 1 });
                    out.push(Instruction::PutList {
                        head: Operand::X(0),
                        tail: Operand::Y(Y_TMP_BASE),
                        dst: Reg::Y(Y_TMP_BASE),
                    });
                }
                out.push(Instruction::Move { src: Operand::Y(Y_TMP_BASE), dst: Reg::X(0) });
                out.push(Instruction::CallExt { arity: 1, mfa: Mfa::new("erlang", "list_to_tuple", 1) });
                out.push(Instruction::Move { src: Operand::X(0), dst: Reg::Y(Y_DST_TMP) });
                match dst {
                    Reg::Y(dy) if is_spilled_y(dy) => {
                        out.push(Instruction::Move { src: Operand::Y(Y_SPILL_TAB), dst: Reg::X(0) });
                        out.push(Instruction::Move { src: Operand::Int(dy as i64), dst: Reg::X(1) });
                        out.push(Instruction::Move { src: Operand::Y(Y_DST_TMP), dst: Reg::X(2) });
                        out.push(Instruction::CallExt { arity: 3, mfa: Mfa::new("sunbeam_rt", "spill_put", 3) });
                        for (si, &xr) in live_x.iter().enumerate() {
                            out.push(Instruction::Move {
                                src: Operand::Y(Y_SAVE_BASE + si as u32),
                                dst: Reg::X(xr),
                            });
                        }
                    }
                    Reg::X(dx) => {
                        for (si, &xr) in live_x.iter().enumerate() {
                            if xr != dx {
                                out.push(Instruction::Move {
                                    src: Operand::Y(Y_SAVE_BASE + si as u32),
                                    dst: Reg::X(xr),
                                });
                            }
                        }
                        out.push(Instruction::Move { src: Operand::Y(Y_DST_TMP), dst: Reg::X(dx) });
                    }
                    other_dst => {
                        out.push(Instruction::Move { src: Operand::Y(Y_DST_TMP), dst: other_dst });
                        for (si, &xr) in live_x.iter().enumerate() {
                            out.push(Instruction::Move {
                                src: Operand::Y(Y_SAVE_BASE + si as u32),
                                dst: Reg::X(xr),
                            });
                        }
                    }
                }
                continue;
            }
        }

        // General path handles ALL instructions cleanly!
        let mut src_map: HashMap<u32, u32> = HashMap::new();
        if !srcs.is_empty() {
            // Save currently-initialized X registers before calling `spill_get/2`
            for (si, &xr) in live_x.iter().enumerate() {
                out.push(Instruction::Move {
                    src: Operand::X(xr),
                    dst: Reg::Y(Y_SAVE_BASE + si as u32),
                });
            }
            for (i, &sy) in srcs.iter().enumerate() {
                let tmp_y = Y_TMP_BASE + (i as u32);
                src_map.insert(sy, tmp_y);
                out.push(Instruction::Move { src: Operand::Y(Y_SPILL_TAB), dst: Reg::X(0) });
                out.push(Instruction::Move { src: Operand::Int(sy as i64), dst: Reg::X(1) });
                out.push(Instruction::CallExt { arity: 2, mfa: Mfa::new("sunbeam_rt", "spill_get", 2) });
                out.push(Instruction::Move { src: Operand::X(0), dst: Reg::Y(tmp_y) });
            }
            // Restore live X registers
            for (si, &xr) in live_x.iter().enumerate() {
                out.push(Instruction::Move {
                    src: Operand::Y(Y_SAVE_BASE + si as u32),
                    dst: Reg::X(xr),
                });
            }
        }

        // Re-ensure heap space after any `spill_get` call_ext for allocating instructions
        if !srcs.is_empty() {
            let live_count = live_x.iter().copied().max().map(|m| m + 1).unwrap_or(0);
            match &instr {
                Instruction::PutList { .. } => {
                    out.push(Instruction::TestHeap { heap_need: HeapNeed::Words(2), live: live_count });
                }
                Instruction::PutTuple2 { elements, .. } => {
                    out.push(Instruction::TestHeap {
                        heap_need: HeapNeed::Words((elements.len() as u32) + 1),
                        live: live_count,
                    });
                }
                _ => {}
            }
        }

        let mut dst_map: HashMap<u32, u32> = HashMap::new();
        for (i, &dy) in dsts.iter().enumerate() {
            dst_map.insert(dy, Y_DST_TMP + (i as u32));
        }
        // Only 1 dst except GetList (2 dsts) — if 2 dsts, use Y_DST_TMP and Y_TMP_BASE + srcs.len()
        if dsts.len() > 1 {
            dst_map.clear();
            for (i, &dy) in dsts.iter().enumerate() {
                let ty = if i == 0 { Y_DST_TMP } else { Y_TMP_BASE + (srcs.len() as u32) + (i as u32) };
                dst_map.insert(dy, ty);
            }
        }

        rewrite_instr_regs(&mut instr, &src_map, &dst_map);
        out.push(instr);

        if !dsts.is_empty() {
            // Compute live X regs AFTER the instruction (same as live_x, plus any Reg::X dst)
            for (si, &xr) in live_x.iter().enumerate() {
                out.push(Instruction::Move {
                    src: Operand::X(xr),
                    dst: Reg::Y(Y_SAVE_BASE + si as u32),
                });
            }
            for &dy in &dsts {
                let ty = dst_map[&dy];
                out.push(Instruction::Move { src: Operand::Y(Y_SPILL_TAB), dst: Reg::X(0) });
                out.push(Instruction::Move { src: Operand::Int(dy as i64), dst: Reg::X(1) });
                out.push(Instruction::Move { src: Operand::Y(ty), dst: Reg::X(2) });
                out.push(Instruction::CallExt { arity: 3, mfa: Mfa::new("sunbeam_rt", "spill_put", 3) });
            }
            for (si, &xr) in live_x.iter().enumerate() {
                out.push(Instruction::Move {
                    src: Operand::Y(Y_SAVE_BASE + si as u32),
                    dst: Reg::X(xr),
                });
            }
        }
    }

    out
}
