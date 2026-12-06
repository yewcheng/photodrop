// PhotoDrop log relay: a Cloudflare Worker that takes problem logs from the app and adds them
// as comments on the "Phone logs" issue in the private photodrop repo.
// The GitHub key lives here as the secret GITHUB_TOKEN (fine-grained, photodrop only, Issues read and write),
// so the app carries no key. This address can only accept a small log; it can't read anything.

const REPO = "yewcheng/photodrop";
const TITLE = "Phone logs";
const MAX_BYTES = 64 * 1024;
const PER_HOUR = 30; // per phone address, best effort

const recent = new Map(); // ip -> timestamps, per Worker instance

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (request.method === "GET" && url.pathname === "/") return new Response("PhotoDrop log relay\n");
    if (request.method !== "POST" || url.pathname !== "/log") return new Response("Not found", { status: 404 });
    if (!request.headers.get("User-Agent")?.includes("PhotoDrop")) return new Response("Forbidden", { status: 403 });

    const ip = request.headers.get("CF-Connecting-IP") || "?";
    const now = Date.now();
    const times = (recent.get(ip) || []).filter((t) => now - t < 3600_000);
    if (times.length >= PER_HOUR) return new Response("Too many", { status: 429 });
    times.push(now);
    recent.set(ip, times);

    const body = await request.text();
    if (!body.trim() || body.length > MAX_BYTES) return new Response("Bad size", { status: 413 });
    const version = (request.headers.get("X-PhotoDrop-Version") || "?").slice(0, 20);
    const system = (request.headers.get("X-PhotoDrop-iOS") || "?").slice(0, 20);
    const device = (request.headers.get("X-PhotoDrop-Device") || "?").slice(0, 12);
    // Fences in the log can't break out of the code block.
    const text = body.replaceAll("```", "'''");

    const issue = await issueNumber(env);
    if (!issue) return new Response("GitHub unavailable", { status: 502 });
    const ok = await github(env, `issues/${issue}/comments`, "POST", {
      body: `PhotoDrop ${version}, iOS ${system}, phone ${device}\n\n\`\`\`\n${text}\n\`\`\``,
    });
    return ok ? new Response("ok") : new Response("GitHub refused", { status: 502 });
  },
};

let cachedIssue = null;

async function issueNumber(env) {
  if (cachedIssue) return cachedIssue;
  const open = await github(env, `issues?state=open&per_page=100`, "GET");
  const found = Array.isArray(open) ? open.find((i) => i.title === TITLE && !i.pull_request) : null;
  if (found) return (cachedIssue = found.number);
  const made = await github(env, "issues", "POST", { title: TITLE, body: "Problem logs PhotoDrop sends by itself, through the log relay." });
  return made?.number ? (cachedIssue = made.number) : null;
}

async function github(env, path, method, json) {
  const response = await fetch(`https://api.github.com/repos/${REPO}/${path}`, {
    method,
    headers: {
      Authorization: `Bearer ${env.GITHUB_TOKEN}`,
      Accept: "application/vnd.github+json",
      "User-Agent": "photodrop-log-relay",
      ...(json ? { "Content-Type": "application/json" } : {}),
    },
    body: json ? JSON.stringify(json) : undefined,
  });
  if (!response.ok) return null;
  return response.json();
}
