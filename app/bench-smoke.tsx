import { mount } from "nsh";
import { BenchSurface } from "./surfaces/bench";

// Smoke entry: the bench surface on its own (no window chrome), for
// bench.test.tsx.
mount(() => <BenchSurface />);
