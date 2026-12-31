# TigerStyle LSP for Sublime Text

This package runs tigerstyle-lsp in Sublime Text and displays its findings and fixes in the editor.

The package requires the [LSP](https://packagecontrol.io/packages/LSP) package, and the `tigerstyle-lsp` executable must be on your PATH.

## Installation

Copy `LSP-tigerstyle` to the `Packages` directory of Sublime Text, and restart Sublime Text.

| Platform | Directory |
|---|---|
| Linux | `~/.config/sublime-text/Packages/` |
| macOS | `~/Library/Application Support/Sublime Text/Packages/` |
| Windows | `%APPDATA%\Sublime Text\Packages\` |

## Settings

To open the settings, select **Preferences: LSP-tigerstyle Settings** in the command palette.

| Setting | Description | Default |
|---|---|---|
| `tigerstyle.configurationPreference` | The settings that have priority. `filesystemFirst` prefers `tigerstyle.toml`, `editorFirst` prefers the editor and `editorOnly` ignores `tigerstyle.toml`. | `filesystemFirst` |
| `tigerstyle.extendSelect` | The rules to enable in addition to the default rules. | `[]` |
| `tigerstyle.fixOnSave` | The safe fixes are applied when a file is saved. | `false` |
| `tigerstyle.ignore` | The rules to disable. | `[]` |
| `tigerstyle.preview` | The rules that may still change are enabled. | `false` |
| `tigerstyle.select` | The rules to enable instead of the default rules. | Not set |

`tigerstyle.enabledRules` is an alias for `tigerstyle.extendSelect`, and `tigerstyle.disabledRules` is an alias for `tigerstyle.ignore`.

If `tigerstyle.select` is an empty list, all rules are disabled.

You can also set the limits `assertionsPerFunctionMin`, `declarationDistanceMax`, `elseIfChainMax`, `functionLinesMax`, `lineLengthMax`, `nestingDepthMax` and `parametersMax` with the `tigerstyle.` prefix. If a limit is not set, the value in `tigerstyle.toml` is used.

## Without the Package

You can also add the server to `clients` in `LSP.sublime-settings`:

```json
{
    "clients": {
        "tigerstyle-lsp": {
            "enabled": true,
            "command": ["tigerstyle-lsp", "server"],
            "selector": "source.go | source.js | source.jsx | source.odin | source.python | source.rust | source.ts | source.tsx | source.zig",
            "settings": {
                "tigerstyle.configurationPreference": "filesystemFirst",
                "tigerstyle.fixOnSave": false,
                "tigerstyle.preview": false
            }
        }
    }
}
```
