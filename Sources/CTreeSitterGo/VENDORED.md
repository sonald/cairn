# Vendored tree-sitter-go grammar

- Upstream: https://github.com/tree-sitter/tree-sitter-go
- Base: release tag `v0.25.0` (tag time 2025-08-29T06:17:40Z), obtained as the
  Go module `github.com/tree-sitter/tree-sitter-go@v0.25.0` from the module
  proxy, because GitHub was unreachable on the first vendoring day. The module
  zip is the repository tree at that tag; `go mod download` verified it
  against the Go checksum database.
  - Module hash (`go.sum`): `h1:cEB0Q3LHgZtS+ECHx9wcP7AwzoOddJFQCVmytX42cVU=`
  - Module zip SHA-256: `e4501d10db1aee5f0b15354f4ae31296d8d8a93282a85d12302e6c682944438a`
- Patched with the `grammar.js` changes of two upstream pull requests that
  were still open on 2026-12-05 (no release after v0.25.0 had them):
  - #202 "accept an expression as the first argument of new (Go 1.26)"
    (fixes #201)
  - #198 "Support typeparameter added in golang 1.27" (methods with type
    parameters; fixes #200)
- Generated with tree-sitter-cli 0.25.8 (`cargo install tree-sitter-cli
  --version 0.25.8 --locked`), the generator upstream used for v0.25.0:
  `tree-sitter generate` on the unpatched tag reproduces the previously
  vendored `parser.c` and `node-types.json` byte for byte.
- `parser.c` SHA-256: `5bb96a457e0c0c11cfbbe876ec52b989718f884e75ed37dbd29cfac368ce1560`
- Vendored date: 2026-11-11 (v0.25.0), re-generated with the patch 2026-12-05
- Vendoring method: by hand; `scripts/vendor-treesitter.sh` does not cover
  this target.
- License: MIT; see `LICENSE` in this directory.

The `grammar.js` patch, applied to the v0.25.0 tree before generating:

```diff
@@ conflicts
     [$.parameter_declaration, $._simple_type],
+    [$.type_parameter_declaration, $._simple_type],
     [$.type_parameter_declaration, $._simple_type, $._expression],
@@ method_declaration
       field('name', $._field_identifier),
+      field('type_parameters', optional($.type_parameter_list)),
       field('parameters', $.parameter_list),
@@ special_argument_list
       optional(seq(
-        $._type,
+        choice(prec.dynamic(2, $._type), $._expression),
         repeat(seq(',', $._expression)),
```

`node-types.json` gains the optional `type_parameters` field on
`method_declaration`; the `tree_sitter/` headers are unchanged.

Checked on 2026-12-05: the upstream corpus passes (67/67); Go 1.27.4's
standard library (6,828 files outside `testdata`) has 0 files with error
nodes (7 before); the parse trees of the other 6,821 files are identical to
the unpatched grammar's. When upstream releases these changes, re-vendor from
the release and drop the patch.

The generated `parser.c` and `node-types.json` are vendored along with the
generated `tree_sitter/parser.h`, `tree_sitter/alloc.h` and
`tree_sitter/array.h` headers needed to compile them without Node or Cargo.
The grammar has no external scanner. It is ABI 15.
