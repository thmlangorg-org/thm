const vscode = require("vscode");
const { LanguageClient } = require("vscode-languageclient/node");

let client;

async function activate(context) {
  const config = vscode.workspace.getConfiguration("thm.languageServer");
  const command = config.get("path", "thmlsp");
  const args = config.get("args", []);

  client = new LanguageClient(
    "thmLanguageServer",
    "Thm Language Server",
    {
      command,
      args,
      options: { cwd: vscode.workspace.workspaceFolders?.[0]?.uri.fsPath }
    },
    {
      documentSelector: [{ scheme: "file", language: "thm" }],
      outputChannelName: "Thm Language Server"
    }
  );
  context.subscriptions.push(client);
  await client.start();
}

async function deactivate() {
  if (client) {
    await client.stop();
    client = undefined;
  }
}

module.exports = { activate, deactivate };
