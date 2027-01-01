/**
 * Runs the Lambda image the way Lambda does (read-only files, a writable /tmp) against a small
 * stand-in for S3, and checks that a PDF comes back. Needs Linux and Docker.
 *
 *   node docker-smoke-test.mjs <image>
 */
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createServer } from "node:http";

const image = process.argv[2] ?? "confusion-matrix-layer";
const S3_PORT = 9000;
const HANDLER_URL = "http://127.0.0.1:8080/2015-03-31/functions/function/invocations";

const docker = (...args) => execFileSync("docker", args, { encoding: "utf8" });

function makePdf(texts) {
  const pageIds = texts.map((_, i) => 4 + i * 2);
  const objects = [
    "<</Type/Catalog/Pages 2 0 R>>",
    `<</Type/Pages/Kids[${pageIds.map((id) => `${id} 0 R`).join(" ")}]/Count ${texts.length}>>`,
    "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>",
  ];
  texts.forEach((text, i) => {
    const content = `BT /F1 36 Tf 72 700 Td (${text}) Tj ET`;
    objects.push(
      `<</Type/Page/Parent 2 0 R/MediaBox[0 0 612 792]/Resources<</Font<</F1 3 0 R>>>>/Contents ${pageIds[i] + 1} 0 R>>`,
      `<</Length ${content.length}>>\nstream\n${content}\nendstream`
    );
  });

  let pdf = "%PDF-1.4\n";
  const offsets = objects.map((object, i) => {
    const offset = pdf.length;
    pdf += `${i + 1} 0 obj\n${object}\nendobj\n`;
    return String(offset).padStart(10, "0");
  });
  const xref = pdf.length;
  pdf += `xref\n0 ${objects.length + 1}\n0000000000 65535 f \n${offsets.map((o) => `${o} 00000 n \n`).join("")}`;
  pdf += `trailer<</Size ${objects.length + 1}/Root 1 0 R>>\nstartxref\n${xref}\n%%EOF`;
  return Buffer.from(pdf, "latin1");
}

const input = makePdf(["Page one", "Page two"]);
const uploads = new Map();
const s3 = createServer(async (request, response) => {
  const key = new URL(request.url, "http://s3").pathname;
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  if (request.method === "PUT") {
    uploads.set(key, Buffer.concat(chunks));
    response.end();
  } else if (key === "/in/two-pages.pdf") {
    response.end(input);
  } else {
    response.writeHead(404).end();
  }
});

async function invoke(config) {
  const body = JSON.stringify({
    tenantId: "tenant",
    documentId: "doc",
    inputS3Bucket: "in",
    inputS3Key: "two-pages.pdf",
    outputS3Bucket: "out",
    config,
  });
  // The container needs a moment before it accepts requests.
  for (let attempt = 1; ; attempt++) {
    try {
      return await (await fetch(HANDLER_URL, { method: "POST", body })).json();
    } catch (error) {
      if (attempt === 20) throw error;
      await new Promise((resolve) => setTimeout(resolve, 500));
    }
  }
}

await new Promise((resolve) => s3.listen(S3_PORT, "127.0.0.1", resolve));
const container = docker(
  "run", "--detach", "--network", "host", "--read-only", "--tmpfs", "/tmp",
  "--env", `AWS_ENDPOINT_URL_S3=http://127.0.0.1:${S3_PORT}`,
  "--env", "AWS_REGION=us-east-1",
  "--env", "AWS_ACCESS_KEY_ID=test",
  "--env", "AWS_SECRET_ACCESS_KEY=test",
  "--env", "AWS_REQUEST_CHECKSUM_CALCULATION=when_required",
  image
).trim();

try {
  const result = await invoke({ dpi: 72 });
  console.log(result);
  assert.equal(result.success, true);
  assert.equal(result.pageCount, 2);
  const output = uploads.get(`/out/${result.outputS3Key}`);
  assert.ok(output, "nothing was uploaded");
  assert.equal(output.subarray(0, 5).toString(), "%PDF-");
  // A 612 x 792 point page is exactly that many pixels at 72 DPI.
  assert.match(output.toString("latin1"), /\/Width 612\b/);

  const rejected = await invoke({ dpi: -1 });
  console.log(rejected);
  assert.equal(rejected.success, false);

  console.log("The image works.");
} catch (error) {
  console.error(docker("logs", container));
  throw error;
} finally {
  docker("rm", "--force", container);
  s3.close();
}
