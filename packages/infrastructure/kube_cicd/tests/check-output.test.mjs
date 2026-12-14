import assert from "node:assert/strict";
import { test } from "node:test";
import { checkOutput } from "../scripts/check-output.mjs";

test("success and failure outputs use their matching status icon", () => {
  assert.equal(checkOutput("test passed", "https://argo.example", "Done.", undefined, "success").title, "✅ test passed");
  assert.equal(checkOutput("Registration failed", "https://argo.example", "Could not register.", undefined, "failure").title,
    "❌ Registration failed");
  assert.equal(checkOutput("Submit failed", "https://argo.example", "Could not submit.", undefined, "failure").title,
    "❌ Submit failed");
  assert.equal(checkOutput("test cancelled", "https://argo.example", "Stopped.", undefined, "cancelled").title, "test cancelled");
});
