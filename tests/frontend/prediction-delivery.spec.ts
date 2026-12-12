import { expect, test } from "../../src/frontend/test-support/playwright";

test("prediction terminal requires contiguous coverage, exact entities and the current generation", async ({ page }) => {
  await page.goto("/static/");
  const result = await page.evaluate(async () => {
    const path = "/static/src/domain/predictionDelivery.ts";
    const { PredictionAssembly, predictionProtocol, manifestProtocol } = await import(path);
    const chunk = (sequence: number) => ({ type: "maneuver_result", command: "maneuver.preview", progress: true, ok: true,
      trajectory: { schema: predictionProtocol, job_id: "job", generation: "g", sequence, kind: "chunk",
        start_index: sequence*2, body_ids: ["ship"], required_ids: ["ship"], coverage: [sequence*2, sequence*2+1] },
      preview: { times_s: [sequence*2, sequence*2+1], tracks_m: { ship: [[1, 2, 3], [4, 5, 6]] },
        velocities_m_s: { ship: [[1, 0, 0], [1, 0, 0]] }, nodes: [], complete: false } });
    const final = { ...chunk(2), progress: false, preview_token: "token", preview: { complete: true },
      trajectory: { ...chunk(2).trajectory, kind: "final", total_points: 4, coverage: [0, 3] } };
    const valid = new PredictionAssembly("job");
    valid.accept(chunk(0)); valid.accept(chunk(1));
    const complete = valid.accept(final);
    const late = valid.accept(chunk(1));
    const v2 = new PredictionAssembly("job", manifestProtocol);
    const block = (sequence: number) => ({ ...chunk(sequence),
      trajectory: { ...chunk(sequence).trajectory, schema: manifestProtocol } });
    const first = v2.accept(block(0));
    v2.accept(block(1));
    const published = v2.accept({ ...final, trajectory: { ...final.trajectory, schema: manifestProtocol },
      preview: { ...final.preview, nodes: [{ node_id: "burn" }] } });
    const wrongVersion = new PredictionAssembly("job", manifestProtocol).accept(chunk(0));
    const premature = new PredictionAssembly("job", manifestProtocol).accept({ ...block(0), preview_token: "early" });
    const faults = [
      [chunk(0), final], // missing last
      [final, chunk(0)], // final early
      [chunk(0), chunk(0)], // duplicate
      [chunk(1)], // out of order
      [chunk(0), { ...chunk(1), trajectory: { ...chunk(1).trajectory, generation: "old" } }],
      [chunk(0), chunk(1), { ...final, trajectory: { ...final.trajectory, body_ids: ["other"] } }],
    ].map((packets) => { const reader = new PredictionAssembly("job"); return packets.map((p) => reader.accept(p)).some((p) => p.ok === false); });
    return { times: complete.preview.times_s, token: complete.preview_token, complete: complete.preview.complete,
      late: late.ok === false, faults, manifest: [first.preview.nodes.length, published.preview.nodes[0].node_id,
        published.preview_token, wrongVersion.ok, premature.ok] };
  });
  expect(result).toEqual({ times: [0, 1, 2, 3], token: "token", complete: true, late: true, faults: Array(6).fill(true),
    manifest: [0, "burn", "token", false, false] });
});
