import { mount, signal, Text, View } from "nsh";
import { checkWorkshopManifest, installedWorkshopItemIds, missingWorkshopItems } from "./workshop";

// Pure parser and detector results as text, for workshop.test.tsx.
const ACF = `"AppWorkshop"
{
\t"appid"\t\t"881100"
\t// stale manifest: six installed entries
\t"WorkshopItemsInstalled"
\t{
\t\t"2442641701" { "size" "2101" "manifest" "1983496176656890179" }
\t\t"3032128572" { "size" "28475454" "manifest" "2879579704598208965" }
\t\t"3338209310" { "size" "731976" "manifest" "5043083265935465136" }
\t\t"3357618827" { "size" "55986961" "manifest" "8161018601039223725" }
\t\t"3386002831" { "size" "124341" "manifest" "6343747217883679351" }
\t\t"3457095839" { "size" "142744111" "manifest" "3750544062387930266" }
\t}
\t"WorkshopItemDetails"
\t{
\t\t"9999999999" { "manifest" "1" }
\t}
}
`;

function probe() {
  const lines = signal<string[]>([]);
  const add = (line: string) => lines.set([...lines(), line]);

  add(`installed: ${installedWorkshopItemIds(ACF)?.join(",") ?? "none"}`);
  add(`missing: ${missingWorkshopItems(ACF, ["2442641701", "3032128572"]).join(",")}`);
  const invalid = installedWorkshopItemIds("not a manifest {{");
  add(`invalid: ${invalid === null ? "none" : invalid.join(",")}`);

  void (async () => {
    const stale = await checkWorkshopManifest({
      home: "/home/test",
      readFile: async () => ACF,
      readdir: async (path) => {
        if (path.endsWith("/content/881100")) {
          return ["2442641701", "3032128572", "3338209310", "3357618827", "3386002831"];
        }
        return ["init.lua"];
      },
    });
    add(stale.state === "stale"
      ? `stale: ${stale.missing.join(",")} total=${stale.total}`
      : `stale: ${stale.state}`);

    const emptyDir = await checkWorkshopManifest({
      home: "/home/test",
      readFile: async () => ACF,
      readdir: async (path) => {
        if (path.endsWith("/content/881100")) {
          return ["2442641701", "3032128572", "3338209310", "3357618827", "3386002831", "3457095839"];
        }
        return path.endsWith("/3457095839") ? [] : ["init.lua"];
      },
    });
    add(emptyDir.state === "stale"
      ? `empty: ${emptyDir.missing.join(",")}`
      : `empty: ${emptyDir.state}`);

    const healthy = await checkWorkshopManifest({
      home: "/home/test",
      readFile: async () => ACF,
      readdir: async (path) => {
        if (path.endsWith("/content/881100")) {
          return ["2442641701", "3032128572", "3338209310", "3357618827", "3386002831", "3457095839"];
        }
        return ["init.lua"];
      },
    });
    add(`healthy: ${healthy.state}`);

    const absent = await checkWorkshopManifest({
      home: "/home/test",
      readFile: async () => {
        throw new Error("ENOENT");
      },
      readdir: async () => [],
    });
    add(`absent: ${absent.state}`);

    const noContent = await checkWorkshopManifest({
      home: "/home/test",
      readFile: async () => ACF,
      readdir: async () => {
        throw new Error("ENOENT");
      },
    });
    add(noContent.state === "stale" ? `no-content: ${noContent.missing.length}` : `no-content: ${noContent.state}`);
  })();

  return (
    <View class="gap-1">
      <Each of={lines()}>
        {(line) => <Text>{line()}</Text>}
      </Each>
    </View>
  );
}

mount(probe);
