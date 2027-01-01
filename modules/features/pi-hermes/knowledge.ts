import type {
  HttpRequest,
  HttpResponse,
} from "@earendil-works/pi-roam/v1/server";
import {
  intakeRequest,
  publicationRequest,
  runKnowledge,
} from "./library-client.ts";

export async function knowledge(
  request: HttpRequest,
  person: string,
  run = runKnowledge,
  publication = publicationRequest,
  inbox = intakeRequest,
): Promise<HttpResponse> {
  const invalid: HttpResponse = { kind: "error", status: 400 };
  if (request.headers.get("content-type") !== "application/json")
    return invalid;
  const body = (await request.json().catch(() => null)) as Record<
    string,
    unknown
  > | null;
  if (
    !body ||
    Object.keys(body).some(
      (k) => !["action", "value", "code", "page"].includes(k),
    )
  )
    return invalid;
  const { action, value = "", code, page = 1 } = body;
  if (
    typeof value !== "string" ||
    value.length > 500 ||
    typeof action !== "string"
  )
    return invalid;
  const ok = (data: object): HttpResponse => ({
    kind: "json",
    headers: { "Cache-Control": "no-store" },
    value: data,
  });
  const wiki = /^[a-z0-9][a-z0-9-]{0,71}$/.test(value);
  try {
    switch (action) {
      case "list":
        return ok(JSON.parse(await run(["list"])));
      case "pages":
        return wiki ? ok(JSON.parse(await run(["pages", value]))) : invalid;
      case "read":
      case "related":
      case "sources":
        if (!/^[a-zA-Z0-9][a-zA-Z0-9._-]*$/.test(value)) return invalid;
        return ok(JSON.parse(await run([action, value])));
      case "search":
        if (!value.trim()) return invalid;
        return ok(
          JSON.parse(
            await run([
              "search",
              "--limit",
              "20",
              "--max-tokens",
              "8000",
              "--sources",
              "--",
              value,
            ]),
          ),
        );
      case "inbox":
        if (
          value.length > 160 ||
          !Number.isSafeInteger(page) ||
          Number(page) < 1
        )
          return invalid;
        return ok({
          text: await inbox({ view: "inbox", folder: value, page }),
        });
      case "books":
      case "proposals":
      case "intake-status":
        return ok({ text: await run([action]) });
      case "status":
      case "preview":
      case "publish": {
        if (!wiki) return invalid;
        if (
          action === "publish" &&
          (typeof code !== "string" || !/^[a-f0-9]{10}$/.test(code))
        )
          return invalid;
        // One active browser preview per owner and wiki. Conversation tickets are separate.
        const report = await publication({
          scope: ["knowledge-app", person],
          wiki: value,
          action,
          format: "app",
          code: action === "publish" ? code : undefined,
        });
        if (action !== "preview") return ok({ text: report });
        // Coverage warnings precede the JSON record. Never infer approval from book text.
        const lines = report.trimEnd().split("\n");
        const last = lines.pop() ?? "";
        if (!last.startsWith("{")) return ok({ text: report });
        const preview = JSON.parse(last);
        if (
          !preview.diff ||
          !preview.books?.length ||
          !/^[a-f0-9]{10}$/.test(preview.code)
        )
          throw Error();
        return ok({ text: lines.join("\n"), preview });
      }
      default:
        return invalid;
    }
  } catch {
    return { kind: "error", status: 503 };
  }
}
