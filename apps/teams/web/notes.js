// Shows the notes of one team, and every new one as soon as somebody makes it. The app says who may see them, and who has
// no login is sent to the page for it.
const choose = document.getElementById("choose");
const add = document.getElementById("add");
const search = document.getElementById("search");
const notes = document.getElementById("notes");
const all = document.getElementById("all");
const bring = document.getElementById("bring");
const problem = document.getElementById("problem");

// ask sends a request, as openapi.json describes it, and gives what came back, or nothing when that is no success.
async function ask(method, path, input) {
	const response = await fetch(path, input === undefined ? { method } : {
		method,
		headers: { "Content-Type": input instanceof File ? "application/jsonl" : "application/json" },
		body: input instanceof File ? input : JSON.stringify(input),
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

let newest = []; // notes of the team
let stop = () => {};
function show() {
	stop();
	all.href = path() + "/all";
	list([]);
	const update = (found) => {
		newest = found;
		problem.textContent = "";
		if (search.value === "") list(newest);
		else find();
	};
	stop = listen(path() + "/live", update, ({ note }) => {
		if (!newest.some(({ id }) => id === note.id)) update([note, ...newest.slice(0, 49)]);
	}, (status) => status === 401 ? location.href = "/login.html" : ask("GET", path())); // which says why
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
		if (answer.error === undefined) list(search.value === "" ? newest : answer);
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
	if ((await ask("POST", path(), { title: new FormData(add).get("title") })) !== undefined) add.reset();
});
// A file has a line for each note, and can have as many as it likes: the browser sends it piece by piece.
bring.addEventListener("change", async () => {
	await ask("POST", path() + "/all", bring.files[0]);
	bring.value = "";
});
document.getElementById("leave").addEventListener("click", async () => {
	if ((await ask("DELETE", "/session")) !== undefined) location.href = "/login.html";
});
show();
