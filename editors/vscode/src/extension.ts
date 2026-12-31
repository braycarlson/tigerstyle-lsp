import { strict as assert } from 'node:assert';
import * as vscode from 'vscode';
import {
    DidChangeConfigurationNotification,
    LanguageClient,
    LanguageClientOptions,
    RevealOutputChannelOn,
    ServerOptions,
} from 'vscode-languageclient/node';

let client: LanguageClient | undefined;

export function activate(context: vscode.ExtensionContext): Promise<void> {
    assert(context.subscriptions !== undefined);

    context.subscriptions.push(
        vscode.commands.registerCommand('tigerstyle.restart', async () => {
            await stop();
            await start(context);
        }),
    );

    context.subscriptions.push(
        vscode.workspace.onDidChangeConfiguration(async (event) => {
            if (!event.affectsConfiguration('tigerstyle')) {
                return;
            }

            if (restarted(event)) {
                await stop();
                await start(context);

                return;
            }

            await client?.sendNotification(DidChangeConfigurationNotification.type, {
                settings: null,
            });
        }),
    );

    return start(context);
}

export async function deactivate(): Promise<void> {
    await stop();
}

function start(context: vscode.ExtensionContext): Promise<void> {
    assert(context.subscriptions !== undefined);

    const settings = vscode.workspace.getConfiguration('tigerstyle');

    if (!settings.get<boolean>('enable', true)) {
        return Promise.resolve();
    }

    const command = settings.get<string>('path', 'tigerstyle-lsp');

    const default_languages = [
        'go',
        'javascript',
        'javascriptreact',
        'odin',
        'python',
        'rust',
        'typescript',
        'typescriptreact',
        'zig',
    ];

    const languages = settings.get<string[]>('languages', default_languages);

    const server: ServerOptions = {
        'args': ['server', ...arguments_of(settings)],
        'command': command,
    };

    const options: LanguageClientOptions = {
        'documentSelector': languages.map((language) => ({ scheme: 'file', language })),
        'initializationOptions': {
            'logFile': settings.get<string>('logFile', ''),
            'logLevel': settings.get<string>('logLevel', 'info'),
        },
        'revealOutputChannelOn': reveal_of(settings.get<string>('showNotifications', 'onError')),
        'synchronize': {
            'fileEvents': [
                vscode.workspace.createFileSystemWatcher('**/.tigerstyle.toml'),
                vscode.workspace.createFileSystemWatcher('**/pyproject.toml'),
                vscode.workspace.createFileSystemWatcher('**/tigerstyle.toml'),
            ],
        },
    };

    client = new LanguageClient('tigerstyle', 'TigerStyle LSP', server, options);

    context.subscriptions.push(client);

    return client.start();
}

async function stop(): Promise<void> {
    if (client === undefined) {
        return;
    }

    await client.stop();

    client = undefined;
}

function restarted(event: vscode.ConfigurationChangeEvent): boolean {
    assert(event.affectsConfiguration('tigerstyle'));

    const restarting = [
        'tigerstyle.arguments',
        'tigerstyle.configPath',
        'tigerstyle.enable',
        'tigerstyle.isolated',
        'tigerstyle.languages',
        'tigerstyle.logFile',
        'tigerstyle.logLevel',
        'tigerstyle.path',
        'tigerstyle.showNotifications',
    ];

    return restarting.some((name) => event.affectsConfiguration(name));
}

function reveal_of(named: string): RevealOutputChannelOn {
    assert(named !== undefined);

    if (named === 'off') {
        return RevealOutputChannelOn.Never;
    }

    if (named === 'always') {
        return RevealOutputChannelOn.Info;
    }

    return RevealOutputChannelOn.Error;
}

function arguments_of(settings: vscode.WorkspaceConfiguration): string[] {
    assert(settings.has('arguments'));

    const passed: string[] = [];
    const config = settings.get<string>('configPath', '');

    if (config.length > 0) {
        passed.push('--config', config);
    }

    if (settings.get<boolean>('isolated', false)) {
        passed.push('--isolated');
    }

    return [...passed, ...settings.get<string[]>('arguments', [])];
}
