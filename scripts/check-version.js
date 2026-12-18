const fs = require("node:fs");

const nimble = fs.readFileSync("thm.nimble", "utf8");
const version = nimble.match(/^version\s*=\s*"([^"]+)"/m)?.[1];
if (!version) throw new Error("Unable to read version from thm.nimble");

const files = [
  ["src/thm.nim", `const VERSION = "${version}"`],
  ["src/thmlsp.nim", `"version": "${version}"`],
  ["src/modules/sys.nim", `stringValue("${version}")`],
];
for (const [path, expected] of files) {
  if (!fs.readFileSync(path, "utf8").includes(expected)) {
    throw new Error(`${path} does not match release version ${version}`);
  }
}
const extensionDir = fs.existsSync("vscode-thm/package.json") ? "vscode-thm" : null;
if (extensionDir) {
  const extension = JSON.parse(fs.readFileSync(`${extensionDir}/package.json`, "utf8"));
  const lock = JSON.parse(fs.readFileSync(`${extensionDir}/package-lock.json`, "utf8"));
  if (extension.version !== version || lock.version !== version ||
      lock.packages[""].version !== version) {
    throw new Error(`VS Code package metadata does not match ${version}`);
  }
} else {
  console.log("VS Code package metadata check skipped: extension source is absent");
}
console.log(`All release metadata matches ${version}`);
