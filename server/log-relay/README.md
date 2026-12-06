# PhotoDrop log relay

A Cloudflare Worker that adds the app's problem logs to the "Phone logs" issue in this repo.
The app sends to `https://photodrop-logs.yewcheng-lee1.workers.dev/log`; nobody types a key into the app.

## Set up (once, in the Cloudflare dashboard)

1. Workers & Pages → Create → Create Worker. Name it `photodrop-logs`, then Deploy.
2. Edit code: replace everything with `worker.js`, then Deploy.
3. On GitHub: Settings → Developer settings → Fine-grained tokens → Generate new token.
   Repository access: Only select repositories → photodrop. Permissions: Issues → Read and write. Nothing else.
4. Back on the Worker: Settings → Variables and Secrets → Add → type Secret, name `GITHUB_TOKEN`, paste the token. Deploy.
5. Open `https://photodrop-logs.yewcheng-lee1.workers.dev` in a browser: it should say "PhotoDrop log relay".

Logs hold only the app's status lines (runs starting, progress, why they stopped, errors), never photos or screenshot text.
