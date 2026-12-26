// Asks POST /session, as openapi.json describes it. The answer brings a cookie, which no script can read.
const problem = document.getElementById("problem");
document.getElementById("login").addEventListener("submit", async (event) => {
	event.preventDefault();
	const { email, password } = Object.fromEntries(new FormData(event.target));
	const response = await fetch("/session", {
		method: "POST",
		headers: { "Content-Type": "application/json" },
		body: JSON.stringify({ email, password }),
	});
	if (response.ok) location.href = "/";
	else problem.textContent = (await response.json()).message;
});
