import { Text, View, mount } from "nsh";
import { mostRecentLoginUser } from "./surfaces/steamCloud";
import { parseRemotecacheCount } from "./surfaces/steamImport";

// Smoke entry rendering the pure parsers' results as text, for
// parsers.test.tsx. Sample inputs mirror the Swift fixtures.
const REMOTECACHE = `"881100"
{
\t"Nolla_Games_Noita/save1"
\t{
\t\t"root"\t\t"12"
\t\t"size"\t\t"42"
\t}
\t"Nolla_Games_Noita/save2"
\t{
\t\t"root"\t\t"12"
\t}
\t"Nolla_Games_Noita/not-root"
\t{
\t\t"root"\t\t"3"
\t\t"metadata"
\t\t{
\t\t\t"root"\t\t"12"
\t\t}
\t}
\t"Other_Game/save"
\t{
\t\t"root"\t\t"12"
\t}
}
`;

const LOGINUSERS = `"users"
{
\t"222"
\t{
\t\t"AccountName"\t\t"marked-user"
\t\t"timestamp"\t\t"100"
\t\t"MostRecent"\t\t"1"
\t}
\t"111"
\t{
\t\t"AccountName"\t\t"other-user"
\t\t"timestamp"\t\t"200"
\t}
}
`;

const LOGINUSERS_NO_RECENT = `"users" {
\t"222" {
\t\t"AccountName"\t\t"newer-user"
\t\t"timestamp"\t\t"200"
\t}
\t"111"
\t{
\t\t"AccountName"\t\t"older-user"
\t\t"timestamp"\t\t"100"
\t}
}
`;

function probe() {
  return (
    <View class="gap-2">
      <Text>remotecache count: {parseRemotecacheCount(REMOTECACHE)}</Text>
      <Text>loginusers most recent: {mostRecentLoginUser(LOGINUSERS) ?? "none"}</Text>
      <Text>loginusers by timestamp: {mostRecentLoginUser(LOGINUSERS_NO_RECENT) ?? "none"}</Text>
      <Text>loginusers single account without timestamp: {mostRecentLoginUser('"users" { "111" { "AccountName" "single-user" } }') ?? "none"}</Text>
      <Text>loginusers empty: {mostRecentLoginUser("") ?? "none"}</Text>
    </View>
  );
}

mount(probe);
