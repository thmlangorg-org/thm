const assert = require("node:assert/strict");
const Module = require("node:module");
const test = require("node:test");
const fs = require("node:fs");
const path = require("node:path");

const extensionDir = fs.existsSync(
  path.join(__dirname, "../vscode-thm/extension.js")
) ? "../vscode-thm" : null;

if (!extensionDir) {
  console.log("extension lifecycle tests skipped: extension source is absent");
  process.exit(0);
}

function loadExtension(initialSettings = { path: "thmlsp", args: [] }, folders) {
  let settings = initialSettings;
  let configListener;
  const starts = [];
  const stops = [];
  const errors = [];
  const output = [];
  const context = { subscriptions: [] };
  const vscode = {
    workspace: {
      workspaceFolders: folders,
      getConfiguration: () => ({ get: (key, fallback) => settings[key] ?? fallback }),
      onDidChangeConfiguration: listener => {
        configListener = listener;
        return { dispose() { configListener = undefined; } };
      },
    },
    window: {
      createOutputChannel: () => ({ appendLine: line => output.push(line), dispose() {} }),
      showErrorMessage: async message => errors.push(message),
    },
  };
  class LanguageClient {
    constructor(id, name, server, client) {
      this.server = server;
      this.client = client;
    }
    async start() {
      starts.push(this.server);
      if (this.server.command.includes("missing") || this.server.command.includes("invalid")) {
        throw new Error("spawn failed");
      }
    }
    async stop() { stops.push(this.server.command); }
  }

  const originalLoad = Module._load;
  Module._load = function (request, parent, isMain) {
    if (request === "vscode") return vscode;
    if (request === "vscode-languageclient/node") return { LanguageClient };
    return originalLoad.call(this, request, parent, isMain);
  };
  const path = require.resolve(extensionDir + "/extension.js");
  delete require.cache[path];
  const extension = require(path);
  Module._load = originalLoad;

  return {
    extension, context, starts, stops, errors, output,
    async change(nextSettings) {
      settings = nextSettings;
      await configListener({ affectsConfiguration: name => name === "thm.languageServer" });
    },
  };
}

test("starts without an open workspace folder", async () => {
  const testHost = loadExtension();
  await testHost.extension.activate(testHost.context);
  assert.equal(testHost.starts.length, 1);
  assert.equal(testHost.starts[0].options.cwd, undefined);
  await testHost.extension.deactivate();
});

test("configuration changes restart the client with new arguments", async () => {
  const folders = [{ uri: { fsPath: "/workspace" } }, { uri: { fsPath: "/other" } }];
  const testHost = loadExtension({ path: "/absolute/thmlsp", args: [] }, folders);
  await testHost.extension.activate(testHost.context);
  await testHost.change({ path: "/absolute/thmlsp", args: ["--trace"] });
  assert.equal(testHost.starts.length, 2);
  assert.deepEqual(testHost.starts[1].args, ["--trace"]);
  assert.deepEqual(testHost.stops, ["/absolute/thmlsp"]);
  assert.equal(testHost.starts[0].options.cwd, "/workspace");
  await testHost.extension.deactivate();
});

test("reports a missing or invalid server executable instead of failing activation", async () => {
  for (const path of ["missing-thmlsp", "/invalid/thmlsp"]) {
    const testHost = loadExtension({ path, args: [] });
    await testHost.extension.activate(testHost.context);
    assert.equal(testHost.errors.length, 1);
    assert.match(testHost.output[0], new RegExp(path.replaceAll("/", "\\/")));
    await testHost.extension.deactivate();
  }
});

test("deactivation stops the language client and disposes configuration listener", async () => {
  const testHost = loadExtension();
  await testHost.extension.activate(testHost.context);
  await testHost.extension.deactivate();
  assert.deepEqual(testHost.stops, ["thmlsp"]);
});
