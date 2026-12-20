const vscode = require("vscode");
let languageClientModule;
try {
  languageClientModule = require("./vendor/node_modules/vscode-languageclient/node");
} catch {
  languageClientModule = require("vscode-languageclient/node");
}
const { LanguageClient } = languageClientModule;

let client;
let configurationListener;
let outputChannel;
let restarting = Promise.resolve();

async function activate(context) {
  outputChannel = vscode.window.createOutputChannel("Thm Language Server");
  context.subscriptions.push(outputChannel);
  await startClient(context);
  configurationListener = vscode.workspace.onDidChangeConfiguration(event => {
    if (event.affectsConfiguration("thm.languageServer")) {
      restarting = restarting.then(() => restartClient(context));
      return restarting;
    }
  });
  context.subscriptions.push(configurationListener);
}

async function startClient(context) {
  const config = vscode.workspace.getConfiguration("thm.languageServer");
  const command = config.get("path", "thmlsp");
  const args = config.get("args", []);
  const folders = vscode.workspace.workspaceFolders;
  const searchPaths = config.get("searchPaths", []);
  const initializationOptions = {
    searchPaths: Array.isArray(searchPaths) ? searchPaths : []
  };
  const candidate = new LanguageClient(
    "thmLanguageServer",
    "Thm Language Server",
    { command, args, options: { cwd: folders?.[0]?.uri.fsPath } },
    {
      documentSelector: [{ scheme: "file", language: "thm" }],
      outputChannelName: "Thm Language Server",
      initializationOptions
    }
  );
  try {
    await candidate.start();
    client = candidate;
    context.subscriptions.push(candidate);
  } catch (error) {
    outputChannel.appendLine(`Unable to start '${command}': ${error.message}`);
    await vscode.window.showErrorMessage(
      `Thm language server failed to start. Check thm.languageServer.path and the Thm output channel.`
    );
    client = undefined;
  }
}

async function restartClient(context) {
  if (client) {
    const previous = client;
    client = undefined;
    await previous.stop();
  }
  await startClient(context);
}

async function deactivate() {
  if (configurationListener) {
    configurationListener.dispose();
    configurationListener = undefined;
  }
  if (client) {
    await client.stop();
    client = undefined;
  }
}

module.exports = { activate, deactivate };
