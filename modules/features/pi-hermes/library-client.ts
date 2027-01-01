import { createConnection } from "node:net";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
export const intakeRequest = (request: object, signal?: AbortSignal) =>
  new Promise<string>((resolve, reject) => {
    const socket = createConnection({
      path: "/run/hermes-ingest.sock",
      signal,
    });
    socket.setEncoding("utf8");
    socket.setTimeout(910000, () => socket.destroy(Error()));
    socket.once("connect", () => socket.write(JSON.stringify(request) + "\n"));
    let data = "";
    socket.on("data", (chunk) => {
      data += chunk;
      if (data.length > 96000) socket.destroy(Error());
    });
    socket.once("error", reject);
    socket.once("close", () => {
      try {
        resolve(JSON.parse(data));
      } catch {
        reject(Error());
      }
    });
  });

export const readReport = async (
  id?: string,
  view = "books",
  wiki?: string,
) => {
  const args =
    view === "proposals" && wiki ? [view, wiki] : id ? [view, id] : [view];
  return runKnowledge(args);
};
export const publicationRequest = (request: object) =>
  new Promise<string>((resolve, reject) => {
    const child = execFile(
      "/run/current-system/sw/bin/knowledge",
      ["publication"],
      { timeout: 120000, maxBuffer: 16 * 1024 * 1024 },
      (error, stdout) => (error ? reject(error) : resolve(stdout)),
    );
    child.stdin?.on("error", reject);
    child.stdin?.end(JSON.stringify(request));
  });

export async function runKnowledge(args: string[]) {
  return (
    await promisify(execFile)("/run/current-system/sw/bin/knowledge", args, {
      timeout: 30000,
      maxBuffer: 16 * 1024 * 1024,
    })
  ).stdout;
}
