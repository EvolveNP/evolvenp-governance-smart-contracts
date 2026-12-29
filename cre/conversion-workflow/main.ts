import { Runner } from "@chainlink/cre-sdk";
import { configSchema, initWorkflow, type Config } from "./src/workflow.ts";

export async function main() {
  const runner = await Runner.newRunner<Config>({ configSchema });
  await runner.run(initWorkflow);
}
main();
