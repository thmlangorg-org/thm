const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { execFileSync } = require("node:child_process");
const source = __dirname;
const lock = JSON.parse(fs.readFileSync(path.join(source, "package-lock.json"), "utf8"));
const manifest = JSON.parse(fs.readFileSync(path.join(source, "package.json"), "utf8"));
const stage = fs.mkdtempSync(path.join(os.tmpdir(), "thm-vsix-"));
const output = path.join(source, `${manifest.name}-${manifest.version}.vsix`);
const entries = [
  "package.json",
  "package-lock.json",
  "README.md",
  "extension.js",
  "language-configuration.json",
  "images",
  "syntaxes",
];

try {
  for (const entry of entries) {
    fs.cpSync(path.join(source, entry), path.join(stage, entry), { recursive: true });
  }
  fs.copyFileSync(path.join(source, "..", "LICENSE"), path.join(stage, "LICENSE.txt"));
  fs.copyFileSync(path.join(source, "..", "CHANGELOG.md"), path.join(stage, "CHANGELOG.md"));
  const nodeModules = path.join(stage, "vendor", "node_modules");
  const copied = new Set();
  function resolvePackage(fromPackage, name) {
    let parent = fromPackage;
    while (true) {
      const candidate = path.posix.join(parent, "node_modules", name);
      if (lock.packages[candidate]) return candidate;
      if (!parent) return "";
      parent = parent.includes("/node_modules/")
        ? parent.slice(0, parent.lastIndexOf("/node_modules/"))
        : "";
    }
  }
  function includeDependencies(fromPackage, dependencies) {
    for (const name of Object.keys(dependencies || {})) {
      const packageKey = resolvePackage(fromPackage, name);
      if (!packageKey || copied.has(packageKey)) continue;
      copied.add(packageKey);
      const relative = packageKey.slice("node_modules/".length);
      fs.cpSync(path.join(source, "node_modules", relative),
        path.join(nodeModules, relative), { recursive: true });
      includeDependencies(packageKey, lock.packages[packageKey].dependencies);
    }
  }
  includeDependencies("", lock.packages[""].dependencies);

  const executable = path.join(source, "node_modules", ".bin",
    process.platform === "win32" ? "vsce.cmd" : "vsce");
  execFileSync(executable,
    ["package", "--allow-missing-repository", "--no-dependencies", "--out", output],
    { cwd: stage, stdio: "inherit", shell: process.platform === "win32" });
} finally {
  fs.rmSync(stage, { recursive: true, force: true });
}
