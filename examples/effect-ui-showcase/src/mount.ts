import { Effect, Fiber, Layer } from "effect";
import { BrowserHost } from "effect/ui/html";
import { ShowcaseApp } from "./ShowcaseApp";

/**
 * Mount the standalone zero-React WasmShake Effect UI showcase into any DOM element.
 * Returns a `dispose` function that cleanly interrupts the Effect UI fiber and unmounts the tree.
 */
export function mountEffectUiShowcase(el: HTMLElement): {
  readonly dispose: () => void;
} {
  const fiber = BrowserHost.mount(ShowcaseApp, {}, el).pipe(
    Layer.launch,
    Effect.runFork,
  );
  return {
    dispose: () => {
      Effect.runFork(Fiber.interrupt(fiber));
    },
  };
}
