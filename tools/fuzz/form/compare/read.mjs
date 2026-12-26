// Does the same as read.odin with the reader that fetch has in Node.
import { readFileSync, writeFileSync } from "node:fs";

const input = readFileSync(0);
const lines = [];
const hexed = (value) => Buffer.from(value).toString("hex");

for (let at = 0; at < input.length; ) {
	const block = () => {
		const from = at + 4;
		at = from + input.readUInt32LE(at);
		return input.subarray(from, at);
	};
	const type = block().toString("latin1");
	const body = block();
	try {
		let line = "ok";
		for (const [name, value] of await new Response(body, { headers: { "content-type": type } }).formData()) {
			line += typeof value === "string" ? ` ${hexed(name)}|||${hexed(value)}` : ` ${hexed(name)}|=${hexed(value.name)}|${hexed(value.type)}|${hexed(await value.arrayBuffer())}`;
		}
		lines.push(line);
	} catch (error) {
		lines.push(`no ${String(error).replace(/[\r\n]+/g, " ")}`);
	}
}
writeFileSync(1, lines.join("\n") + "\n");
