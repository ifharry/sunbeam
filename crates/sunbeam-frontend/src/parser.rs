//! OXC parsing, source location indexing, and TypeScript/JSX transformation.

use std::borrow::Cow;
use std::path::Path;

use oxc_allocator::Allocator;
use oxc_ast::ast::Program;
use oxc_diagnostics::OxcDiagnostic;
use oxc_parser::{ParseOptions, Parser};
use oxc_semantic::SemanticBuilder;
use oxc_span::{SourceType, Span};
use oxc_transformer::{
    DecoratorOptions, EnvOptions, JsxOptions, JsxRuntime, TransformOptions, Transformer,
    TypeScriptOptions,
};
use sunbeam_ir::SpanInfo;

use crate::FrontendError;
use crate::tsconfig::TsConfig;

/// Fast byte-offset to 1-based `(line, col)` mapper for a source file.
#[derive(Debug, Clone)]
pub struct LineIndex {
    line_starts: Vec<u32>,
}

impl LineIndex {
    pub fn new(source: &str) -> Self {
        let mut line_starts = vec![0u32];
        for (i, b) in source.bytes().enumerate() {
            if b == b'\n' {
                line_starts.push((i + 1) as u32);
            }
        }
        Self { line_starts }
    }

    pub fn span_info(&self, span: Span) -> SpanInfo {
        self.offset_to_span_info(span.start)
    }

    pub fn offset_to_span_info(&self, offset: u32) -> SpanInfo {
        let line_idx = match self.line_starts.binary_search(&offset) {
            Ok(idx) => idx,
            Err(idx) => idx.saturating_sub(1),
        };
        let line_start = self.line_starts[line_idx];
        SpanInfo::new((line_idx + 1) as u32, (offset - line_start) + 1)
    }
}

/// Determine the OXC `SourceType` for a file path, handling `.ts`, `.tsx`, `.mts`, `.cts`,
/// `.d.ts`, `.js`, `.jsx`, `.mjs`, `.cjs`.
pub fn source_type_for_path(path: &Path) -> SourceType {
    if let Ok(st) = SourceType::from_path(path) {
        return st;
    }
    match path.extension().and_then(|e| e.to_str()) {
        Some("ts" | "mts" | "cts") => SourceType::ts(),
        Some("tsx") => SourceType::tsx(),
        Some("jsx") => SourceType::jsx(),
        Some("mjs") => SourceType::mjs(),
        Some("cjs") => SourceType::cjs(),
        _ => SourceType::mjs(),
    }
}

/// Build `TransformOptions` for OXC's TypeScript + JSX pipeline based on `tsconfig.json`.
pub fn build_transform_options(tsconfig: Option<&TsConfig>, path: &Path) -> TransformOptions {
    let mut opts = TransformOptions::default();
    opts.env = EnvOptions::default();

    let mut ts_opts = TypeScriptOptions {
        allow_namespaces: true,
        allow_declare_fields: true,
        only_remove_type_imports: false,
        optimize_const_enums: false,
        optimize_enums: false,
        remove_class_fields_without_initializer: false,
        ..TypeScriptOptions::default()
    };

    // Default to Classic JSX runtime so standalone `.tsx` files without `react/jsx-runtime`
    // in node_modules work out-of-the-box with `React.createElement` or custom `jsxFactory`.
    let mut jsx_opts = JsxOptions::enable();
    jsx_opts.runtime = JsxRuntime::Classic;
    jsx_opts.development = false;
    jsx_opts.display_name_plugin = false;
    jsx_opts.pure = false;

    if let Some(cfg) = tsconfig {
        let co = &cfg.compiler_options;
        if co.use_define_for_class_fields == Some(false) {
            ts_opts.remove_class_fields_without_initializer = true;
            opts.assumptions.set_public_class_fields = true;
        }
        if let Some(factory) = &co.jsx_factory {
            ts_opts.jsx_pragma = Cow::Owned(factory.clone());
            jsx_opts.pragma = Some(factory.clone());
        }
        if let Some(frag) = &co.jsx_fragment_factory {
            ts_opts.jsx_pragma_frag = Cow::Owned(frag.clone());
            jsx_opts.pragma_frag = Some(frag.clone());
        }
        if let Some(import_src) = &co.jsx_import_source {
            jsx_opts.import_source = Some(import_src.clone());
        }
        if let Some(jsx_mode) = co.jsx.as_deref() {
            match jsx_mode.to_ascii_lowercase().as_str() {
                "react-jsx" => {
                    jsx_opts.runtime = JsxRuntime::Automatic;
                    jsx_opts.development = false;
                }
                "react-jsxdev" => {
                    jsx_opts.runtime = JsxRuntime::Automatic;
                    jsx_opts.development = true;
                }
                "react" | "react-native" | "preserve" => {
                    jsx_opts.runtime = JsxRuntime::Classic;
                }
                _ => {}
            }
        }
    }

    // Keep decorators preserved in AST so our lowerer handles both legacy and stage-3
    // decorators directly without injecting `@oxc-project/runtime` helper imports.
    opts.decorator = DecoratorOptions {
        legacy: false,
        emit_decorator_metadata: false,
        strict_null_checks: true,
    };
    opts.typescript = ts_opts;
    opts.jsx = jsx_opts;
    if let Some(parent) = path.parent() {
        opts.cwd = parent.to_path_buf();
    }
    opts
}

/// Parse a TypeScript/JavaScript source string with OXC and run TypeScript/JSX transforms.
pub fn parse_and_transform<'a>(
    allocator: &'a Allocator,
    source_text: &'a str,
    path: &Path,
    tsconfig: Option<&TsConfig>,
) -> Result<(Program<'a>, LineIndex), FrontendError> {
    let line_index = LineIndex::new(source_text);
    let source_type = source_type_for_path(path);

    let parse_ret = Parser::new(allocator, source_text, source_type)
        .with_options(ParseOptions {
            allow_return_outside_function: false,
            preserve_parens: true,
            ..ParseOptions::default()
        })
        .parse();

    if !parse_ret.diagnostics.is_empty() {
        return Err(FrontendError::Parse(format_diagnostics(
            path,
            &line_index,
            &parse_ret.diagnostics,
        )));
    }

    let mut program = parse_ret.program;

    // Run OXC TypeScript + JSX transforms when applicable.
    if source_type.is_typescript() || source_type.is_jsx() {
        let sem_ret = SemanticBuilder::new()
            .with_excess_capacity(2.0)
            .with_enum_eval(true)
            .build(&program);
        let scoping = sem_ret.semantic.into_scoping();
        let transform_opts = build_transform_options(tsconfig, path);
        let tx_ret = Transformer::new(allocator, path, &transform_opts)
            .build_with_scoping(scoping, &mut program);

        if !tx_ret.diagnostics.is_empty() {
            return Err(FrontendError::Transform(format_diagnostics(
                path,
                &line_index,
                &tx_ret.diagnostics,
            )));
        }
    }

    Ok((program, line_index))
}

fn format_diagnostics(path: &Path, line_index: &LineIndex, diags: &[OxcDiagnostic]) -> String {
    let mut parts = Vec::with_capacity(diags.len());
    for diag in diags {
        let loc = diag
            .labels
            .as_ref()
            .first()
            .map(|lbl| line_index.offset_to_span_info(lbl.offset() as u32))
            .unwrap_or_else(|| SpanInfo::new(1, 1));
        parts.push(format!(
            "{}:{}:{}: {}",
            path.display(),
            loc.line,
            loc.col,
            diag.message
        ));
    }
    parts.join("\n")
}
