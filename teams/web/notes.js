// Shows the notes of one team. The app says who may see them, and who has no login is sent to the page for it.
const choose = document.getElementById("choose");
const add = document.getElementById("add");
const search = document.getElementById("search");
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

function list(found) {
	notes.replaceChildren(...found.map(({ title }) => Object.assign(document.createElement("li"), { textContent: title })));
}

async function show() {
	list((await ask("GET", path())) ?? []);
}

// What stands in the box goes over a WebSocket with every key. Each message gets one answer, in their order, so the last
// one is to what stands there by then.
let socket;
function find() {
	if (socket?.readyState === WebSocket.CONNECTING) return; // it sends what stands there when it is open
	if (socket?.readyState === WebSocket.OPEN) return socket.send(JSON.stringify({ title: search.value }));
	const mine = (socket = new WebSocket(location.origin.replace("http", "ws") + path() + "/search"));
	mine.addEventListener("open", find);
	mine.addEventListener("message", ({ data }) => {
		if (mine !== socket) return; // another team is there by now
		const answer = JSON.parse(data);
		problem.textContent = answer.error === undefined ? "" : answer.message;
		if (answer.error === undefined) list(answer);
	});
	mine.addEventListener("close", ({ code }) => {
		if (code === 4401) location.href = "/login.html";
	});
}

search.addEventListener("input", find);
choose.addEventListener("submit", (event) => {
	event.preventDefault();
	socket?.close(); // the team is in its address
	socket = undefined;
	search.value = "";
	show();
});
add.addEventListener("submit", async (event) => {
	event.preventDefault();
	if ((await ask("POST", path(), { title: new FormData(add).get("title") })) === undefined) return;
	add.reset();
	if (search.value === "") show();
	else find();
});
document.getElementById("leave").addEventListener("click", async () => {
	if ((await ask("DELETE", "/session")) !== undefined) location.href = "/login.html";
});
show();
