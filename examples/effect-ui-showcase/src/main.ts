import "./styles.css";
import { mountEffectUiShowcase } from "./mount";

export { mountEffectUiShowcase };

const root = document.getElementById("app");
if (root !== null) {
  mountEffectUiShowcase(root);
}
