// Fails the build if the bundled CLI (dist/*.js) contains something that must never ship
// inside a release binary: credentials, or a non-production Atoa host baked in by a build that
// had ATOA_BASE_URL / ATOA_DASHBOARD_URL pointed at dev, UAT, staging or a local server.
//
// The 127.0.0.1 login callback (loopback-server.ts, login.ts) is expected and not flagged, and
// a bare "localhost" (the loopback host check in env.ts) is fine; only localhost with a port is.
// Run after `npm run build`: node scripts/scan-bundle.mjs
import {readFileSync, readdirSync} from "node:fs";

const RULES = [
  ["GitHub token", /\b(?:ghp|gho|ghs|ghu|ghr)_[A-Za-z0-9]{20,}|\bgithub_pat_[A-Za-z0-9_]{20,}/],
  ["AWS access key", /\bA(?:KIA|SIA)[0-9A-Z]{16}\b/],
  ["Private key", /-----BEGIN [A-Z ]*PRIVATE KEY-----/],
  ["Slack token", /\bxox[abprs]-[A-Za-z0-9-]{10,}/],
  ["JWT", /\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/],
  ["Non-production Atoa host", /\b[a-z0-9.-]*(?:dev|uat|staging)[a-z0-9-]*\.(?:atoa\.me|paywithatoa\.co\.uk|paywithatoa\.com)\b/i],
  ["Local server URL", /\blocalhost:\d+/]
];

const files = readdirSync("dist").filter((name) => name.endsWith(".js"));
if (files.length === 0) {
  console.error("scan-bundle: no dist/*.js found; run `npm run build` first.");
  process.exit(1);
}

const findings = [];
for (const name of files) {
  const lines = readFileSync(`dist/${name}`, "utf8").split("\n");
  lines.forEach((line, index) => {
    for (const [label, pattern] of RULES) {
      const match = line.match(pattern);
      if (match) findings.push(`dist/${name}:${index + 1}: ${label}: ${match[0].slice(0, 80)}`);
    }
  });
}

if (findings.length > 0) {
  console.error(`scan-bundle: ${findings.length} finding(s) in the bundle:\n${findings.join("\n")}`);
  process.exit(1);
}
console.log(`scan-bundle: ${files.length} file(s) clean.`);
