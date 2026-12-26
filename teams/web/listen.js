// listen goes on listening at the address of an operation that answers with a Live. It knows nothing of this app, so it can
// be copied as it is.
//
//	first      gets the answer of the operation, and gets it again whenever the connection has begun anew: something may
//	           have been told meanwhile
//	then       gets everything that is told after that. The answer may have had it already
//	refused    gets the status when the app lets this page listen no more, such as 401 when its login is over
//
// What it returns ends it.
function listen(path, first, then, refused) {
	let socket, timer, tries = 0, isOver = false;
	function open() {
		let hear = (answer) => {
			hear = then;
			tries = 0;
			first(answer);
		};
		socket = new WebSocket(location.origin.replace("http", "ws") + path);
		socket.addEventListener("message", ({ data }) => isOver || hear(JSON.parse(data)));
		socket.addEventListener("close", async ({ code }) => {
			let status = code - 4000;
			if (code < 4000 && hear !== then) {
				// A page does not hear why it got no WebSocket. The same request without that wish says it.
				status = await fetch(path).then((response) => response.status, () => 0);
			}
			if (isOver) return;
			if (status >= 400 && status < 500 && status !== 408 && status !== 429) return refused(status);
			// Not at once, and not all at the same time: when an app starts again, all of its pages come back.
			const seconds = Math.min(30, 2 ** tries / 2) * (0.5 + Math.random() / 2);
			tries += 1;
			timer = setTimeout(open, seconds * 1000);
		});
	}
	open();
	return () => {
		isOver = true;
		clearTimeout(timer);
		socket.close();
	};
}
