//! IFF `FOR1`...`BEAM` binary writer with 4-byte chunk alignment, MD5 `vsn`,
//! and `FunT` `old_uniq` finalization matching OTP 29 `beam_asm.erl`.

use crate::chunks::BeamDict;
use crate::error::BeamError;
use crate::etf::EtfTerm;
use crate::md5::md5_slices;

/// Assemble a complete IFF `FOR1`...`BEAM` binary from the finalized dictionary
/// and raw bytecode stream.
pub(crate) fn write_beam_file(
    dict: &BeamDict,
    code: &[u8],
    num_labels: u32,
    num_funcs: u32,
    compress_literals: bool,
) -> Result<Vec<u8>, BeamError> {
    let atom_payload = dict.build_atom_chunk_payload();
    let code_payload = dict.build_code_chunk_payload(code, num_labels, num_funcs);
    let str_payload = dict.build_string_chunk_payload();
    let imp_payload = dict.build_import_chunk_payload();
    let exp_payload = dict.build_export_chunk_payload();
    let mut fun_payload = dict.build_fun_chunk_payload()?;
    let lit_payload = dict.build_literal_chunk_payload(compress_literals)?;
    let loc_payload = dict.build_local_chunk_payload();
    let line_payload = dict.build_line_chunk_payload();

    // Compute module MD5 over essential chunk payloads in the exact OTP order
    // (with `FunT` `old_uniq` fields zeroed, matching `beam_asm:module_md5/1`).
    let mut md5_inputs: Vec<&[u8]> = vec![
        &atom_payload,
        &code_payload,
        &str_payload,
        &imp_payload,
        &exp_payload,
    ];
    if let Some(ref fun) = fun_payload {
        md5_inputs.push(fun);
    }
    if let Some(ref lit) = lit_payload {
        md5_inputs.push(lit);
    }
    let md5 = md5_slices(&md5_inputs);

    // Patch `old_uniq` in every 24-byte `FunT` entry to the top 27 bits of MD5.
    if let Some(ref mut fun) = fun_payload {
        let top32 = u32::from_be_bytes([md5[0], md5[1], md5[2], md5[3]]);
        let old_uniq = top32 >> 5; // <<Uniq:27, _:101/bits>> = MD5
        let count = u32::from_be_bytes([fun[0], fun[1], fun[2], fun[3]]) as usize;
        for i in 0..count {
            let offset = 4 + i * 24 + 20;
            fun[offset..offset + 4].copy_from_slice(&old_uniq.to_be_bytes());
        }
    }

    // Build `Attr` chunk: `[{vsn, [Md5Int128]}]`.
    let md5_u128 = u128::from_be_bytes(md5);
    let attr_term = EtfTerm::List(vec![EtfTerm::Tuple(vec![
        EtfTerm::Atom("vsn".into()),
        EtfTerm::List(vec![EtfTerm::from_u128(md5_u128)]),
    ])]);
    let attr_payload = attr_term.to_etf_bytes()?;

    // Build `CInf` chunk: `[{version, "sunbeam-0.1.0"}, {options, []}, {source, "..."}]`.
    let cinf_term = EtfTerm::List(vec![
        EtfTerm::Tuple(vec![
            EtfTerm::Atom("version".into()),
            EtfTerm::charlist("sunbeam-0.1.0"),
        ]),
        EtfTerm::Tuple(vec![EtfTerm::Atom("options".into()), EtfTerm::Nil]),
        EtfTerm::Tuple(vec![
            EtfTerm::Atom("source".into()),
            EtfTerm::charlist(dict.default_source()),
        ]),
    ]);
    let cinf_payload = cinf_term.to_etf_bytes()?;

    // Collect all chunks into a contiguous buffer (each chunk padded to 4-byte boundary).
    let mut chunks = Vec::new();
    append_chunk(&mut chunks, *b"AtU8", &atom_payload);
    append_chunk(&mut chunks, *b"Code", &code_payload);
    append_chunk(&mut chunks, *b"StrT", &str_payload);
    append_chunk(&mut chunks, *b"ImpT", &imp_payload);
    append_chunk(&mut chunks, *b"ExpT", &exp_payload);
    if let Some(ref fun) = fun_payload {
        append_chunk(&mut chunks, *b"FunT", fun);
    }
    if let Some(ref lit) = lit_payload {
        append_chunk(&mut chunks, *b"LitT", lit);
    }
    append_chunk(&mut chunks, *b"LocT", &loc_payload);
    append_chunk(&mut chunks, *b"Attr", &attr_payload);
    append_chunk(&mut chunks, *b"CInf", &cinf_payload);
    append_chunk(&mut chunks, *b"Line", &line_payload);

    debug_assert_eq!(chunks.len() % 4, 0);

    // Wrap in IFF FOR1...BEAM envelope.
    let form_size = (chunks.len() + 4) as u32;
    let mut out = Vec::with_capacity(12 + chunks.len());
    out.extend_from_slice(b"FOR1");
    out.extend_from_slice(&form_size.to_be_bytes());
    out.extend_from_slice(b"BEAM");
    out.extend_from_slice(&chunks);
    Ok(out)
}

fn append_chunk(out: &mut Vec<u8>, id: [u8; 4], payload: &[u8]) {
    out.extend_from_slice(&id);
    out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    out.extend_from_slice(payload);
    let rem = payload.len() % 4;
    if rem != 0 {
        let pad = 4 - rem;
        for _ in 0..pad {
            out.push(0);
        }
    }
}
