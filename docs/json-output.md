# JSON Output

This page documents the JSON output, which allows another program to process the findings.

`--format json` writes an array with one object for each finding:

```json
[
  {
    "code": "TS032",
    "column": 4,
    "end_column": 13,
    "end_line": 1,
    "file": "sample.rs",
    "fixable": true,
    "line": 1,
    "message": "the name carries uppercase letters; write it in snake_case",
    "related": [],
    "rule": "snake-case-names",
    "severity": "warning",
    "url": "https://github.com/braycarlson/tigerstyle-lsp/blob/main/docs/rules/TS032.md"
  }
]
```

If there are no findings, the array is empty. If a file cannot be read, the error is written to standard error.

`--format json-lines` writes the same objects without the array, and each object is on its own line.

| Key | Description |
|---|---|
| `code` | The code of the rule. |
| `column` | The column where the finding starts. |
| `end_column` | The column after the last character of the finding. |
| `end_line` | The line where the finding ends. |
| `file` | The path of the file. |
| `fixable` | A boolean that is true if the finding has a fix, including an unsafe fix. |
| `line` | The line where the finding starts. |
| `message` | The description of the finding. |
| `related` | A list of related locations with the keys `column`, `file`, `line` and `message`. The list is currently always empty. |
| `rule` | The name of the rule. |
| `severity` | The severity, which is `error`, `warning` or `info`. |
| `url` | The URL of the documentation for the rule. |

Lines and columns start at 1. Columns are counted in characters, not in bytes.

If a file cannot be parsed, the `code` is `tigerstyle-lsp`, the `rule` is empty and the `url` is `null`.

## Statistics

`--statistics` writes one object for each rule instead of one object for each finding:

```json
[
  {
    "code": "TS032",
    "count": 2,
    "fixable": false,
    "fixable_count": 0,
    "name": "snake-case-names",
    "url": "https://github.com/braycarlson/tigerstyle-lsp/blob/main/docs/rules/TS032.md"
  }
]
```

| Key | Description |
|---|---|
| `code` | The code of the rule. |
| `count` | The number of findings. |
| `fixable` | A boolean that is true if `--fix` can fix all of the findings. |
| `fixable_count` | The number of findings that `--fix` can fix. Unsafe fixes are only counted if you use `--unsafe-fixes`. |
| `name` | The name of the rule. |
| `url` | The URL of the documentation for the rule. |

The `full`, `concise` and `grouped` formats also support `--statistics`. The other formats return an error.

## Other Formats

The `junit`, `github`, `gitlab`, `sarif`, `pylint`, `rdjson` and `azure` formats can be read by other tools. Use `--output-file` to write the output to a file.
