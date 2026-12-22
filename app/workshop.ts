import * as fs from "fs/promises";
import process from "process";

// Steam's workshop manifest (appworkshop_881100.acf) is a Valve KeyValues
// text file. It records which workshop items Steam believes are installed.
// If those entries outlive the files under workshop/content/881100 (for
// example after a failed download or a restored config), Noita loads a mod
// with only part of its shader files present. Detect that mismatch; the
// repair is to move the manifest aside while Steam is closed so Steam
// re-downloads every subscribed item on its next launch.

export type VdfValue = string | VdfObject;
export interface VdfObject {
  [key: string]: VdfValue;
}

type Token = { kind: "string" | "{" | "}"; value: string };

function tokenizeVdf(text: string): Token[] {
  const tokens: Token[] = [];
  let i = 0;
  const n = text.length;
  while (i < n) {
    const ch = text[i]!;
    if (ch === " " || ch === "\t" || ch === "\r" || ch === "\n" || ch === "\uFEFF") {
      i++;
      continue;
    }
    if (ch === "/" && text[i + 1] === "/") {
      while (i < n && text[i] !== "\n") i++;
      continue;
    }
    if (ch === "{" || ch === "}") {
      tokens.push({ kind: ch, value: ch });
      i++;
      continue;
    }
    if (ch === '"') {
      i++;
      let value = "";
      while (i < n) {
        const c = text[i]!;
        if (c === "\\") {
          const escaped = text[i + 1];
          if (escaped === "n") value += "\n";
          else if (escaped === "t") value += "\t";
          else if (escaped !== undefined) value += escaped;
          i += 2;
          continue;
        }
        if (c === '"') {
          i++;
          break;
        }
        value += c;
        i++;
      }
      tokens.push({ kind: "string", value });
      continue;
    }
    let value = "";
    while (i < n) {
      const c = text[i]!;
      if (
        c === " " || c === "\t" || c === "\r" || c === "\n" ||
        c === "{" || c === "}" || c === '"'
      ) break;
      value += c;
      i++;
    }
    if (value) tokens.push({ kind: "string", value });
  }
  return tokens;
}

export function parseVdf(text: string): VdfObject {
  const tokens = tokenizeVdf(text);
  let pos = 0;

  function parseObject(stopAtBrace: boolean): VdfObject {
    const out: VdfObject = {};
    while (pos < tokens.length) {
      const token = tokens[pos]!;
      if (token.kind === "}") {
        pos++;
        if (stopAtBrace) return out;
        continue;
      }
      if (token.kind === "{") {
        pos++;
        parseObject(true);
        continue;
      }
      pos++;
      const key = token.value;
      if (pos >= tokens.length) {
        out[key] = "";
        break;
      }
      const next = tokens[pos]!;
      if (next.kind === "{") {
        pos++;
        out[key] = parseObject(true);
      } else if (next.kind === "}") {
        out[key] = "";
      } else {
        pos++;
        out[key] = next.value;
      }
    }
    return out;
  }

  return parseObject(false);
}

/** Item ids recorded under AppWorkshop.WorkshopItemsInstalled, sorted. */
export function installedWorkshopItemIds(acfText: string): string[] | null {
  let root: VdfObject;
  try {
    root = parseVdf(acfText);
  } catch {
    return null;
  }
  const top = root.AppWorkshop;
  const workshop = top && typeof top === "object" ? top : root;
  const installed = workshop.WorkshopItemsInstalled;
  if (!installed || typeof installed === "string") return null;
  return Object.keys(installed).filter((key) => /^\d+$/.test(key)).sort();
}

export function missingWorkshopItems(acfText: string, presentIds: Iterable<string>): string[] {
  const installed = installedWorkshopItemIds(acfText);
  if (!installed) return [];
  const present = new Set(presentIds);
  return installed.filter((id) => !present.has(id));
}

export type WorkshopCheckResult =
  | { state: "ok" }
  | { state: "stale"; missing: string[]; total: number };

export interface WorkshopCheckDeps {
  home?: string;
  readFile?: (path: string, encoding: "utf8") => Promise<string>;
  readdir?: (path: string) => Promise<string[]>;
}

const WORKSHOP_ACF = "Library/Application Support/Steam/steamapps/workshop/appworkshop_881100.acf";
const WORKSHOP_CONTENT = "Library/Application Support/Steam/steamapps/workshop/content/881100";

/**
 * Check whether every workshop item Steam claims is installed still has
 * files on disk. A missing manifest, an unreadable manifest, or a manifest
 * with no installed items is not reported as stale (nothing to recover).
 */
export async function checkWorkshopManifest(deps: WorkshopCheckDeps = {}): Promise<WorkshopCheckResult> {
  const home = deps.home ?? process.env.HOME ?? "";
  const readFile = deps.readFile ?? ((path: string, encoding: "utf8") => fs.readFile(path, encoding));
  const readdir = deps.readdir ?? ((path: string) => fs.readdir(path));

  let text: string;
  try {
    text = await readFile(`${home}/${WORKSHOP_ACF}`, "utf8");
  } catch {
    return { state: "ok" };
  }
  const installed = installedWorkshopItemIds(text);
  if (!installed || installed.length === 0) return { state: "ok" };

  let entries: string[] = [];
  try {
    entries = await readdir(`${home}/${WORKSHOP_CONTENT}`);
  } catch {
    entries = [];
  }
  const dirs = new Set(entries);
  const present: string[] = [];
  for (const id of installed) {
    if (!dirs.has(id)) continue;
    try {
      const files = await readdir(`${home}/${WORKSHOP_CONTENT}/${id}`);
      if (files.length > 0) present.push(id);
    } catch {
      // unreadable item directory counts as missing
    }
  }
  const missing = missingWorkshopItems(text, present);
  if (missing.length === 0) return { state: "ok" };
  return { state: "stale", missing, total: installed.length };
}
