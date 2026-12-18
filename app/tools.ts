// Native helpers must be installed on PATH. NSH grants exact executable names,
// so an arbitrary NOITAFORGE_PIPELINE path cannot safely be executed here.
export function helper(name: string): string {
  return name;
}
