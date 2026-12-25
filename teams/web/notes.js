// Shows the notes of one team. The app says who may see them, and who has no login is sent to the page for it.
const choose = document.getElementById("choose");
const add = document.getElementById("add");
const notes = document.getElementById("notes");
const problem = document.getElementById("problem");

// ask sends a request, as openapi.json describes it, and gives what came back, or nothing when that is no success.
async function ask(method, path, input) {
	const response = await fetch(path, input === undefined ? { method } : {
		method,
		headers: { "Content-Type": "application/json" },
		body: JSON.stringify(input),
	});
	if (response.status === 401) location.href = "/login.html";
	const answer = response.status === 204 ? null : await response.json();
	problem.textContent = response.ok ? "" : answer.message;
	return response.ok ? answer : undefined;
}

const path = () => "/teams/" + new FormData(choose).get("team") + "/notes";

async function show() {
	const found = (await ask("GET", path())) ?? [];
	notes.replaceChildren(...found.map(({ title }) => Object.assign(document.createElement("li"), { textContent: title })));
}

choose.addEventListener("submit", (event) => {
	event.preventDefault();
	show();
});
add.addEventListener("submit", async (event) => {
	event.preventDefault();
	if ((await ask("POST", path(), { title: new FormData(add).get("title") })) === undefined) return;
	add.reset();
	show();
});
document.getElementById("leave").addEventListener("click", async () => {
	if ((await ask("DELETE", "/session")) !== undefined) location.href = "/login.html";
});
show();
