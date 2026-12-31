# TigerStyle LSP for JetBrains IDEs

This plugin runs tigerstyle-lsp in a JetBrains IDE and displays its findings and fixes in the editor.

The plugin requires version 2026.2 or later of PyCharm Professional, IntelliJ IDEA Ultimate, GoLand, RustRover or WebStorm. The Community editions are not supported. The `tigerstyle-lsp` executable must be on your PATH, or you can set its location in **Settings | Tools | TigerStyle**.

## Installation

The build requires JDK 21:

```sh
./gradlew buildPlugin
```

The plugin is written to `build/distributions` as a ZIP archive. To install it, open **Settings | Plugins**, select **Install Plugin from Disk** in the gear menu and choose the archive.

| Task | Description |
|---|---|
| `buildPlugin` | The plugin is built as a ZIP archive. |
| `runIde` | An IDE is started with the plugin installed. |
| `updatePluginsXml` | The file for a custom plugin repository is generated. |
| `verifyPlugin` | The compatibility of the plugin is verified for the IDEs in `gradle.properties`. |

To build with an IDE that is already installed, use `-PtigerstyleIdeHome=/path/to/ide`.

## Settings

The settings are in **Settings | Tools | TigerStyle**, and they apply to all projects. Separate the rules in a list with commas.

| Setting | Description | Default |
|---|---|---|
| Server binary | The location of the `tigerstyle-lsp` executable. | The executable on your PATH. |
| Configuration preference | The settings that have priority. `filesystemFirst` prefers `tigerstyle.toml`, `editorFirst` prefers the IDE and `editorOnly` ignores `tigerstyle.toml`. | `filesystemFirst` |
| Turn on the rules still in preview | The rules that may still change are enabled. | Off |
| Apply the safe fixes on save | The safe fixes are applied when a file is saved. | Off |
| Extend select | The rules to enable in addition to the default rules. | Empty |
| Ignore | The rules to disable. | Empty |
| Select | The rules to enable instead of the default rules. | Empty |

The limits, such as the maximum number of lines in a function, are set in `tigerstyle.toml`.

If you replace the executable while the IDE is running, select **Tools | Restart TigerStyle Server**.
