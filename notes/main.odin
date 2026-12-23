package notes

import "../vow"

main :: proc() {
	vow.run(
		vow.route("GET /notes", list_notes),
		vow.route("GET /notes/:id", get_note),
		vow.route("POST /notes", create_note),
		vow.route("PATCH /notes/:id", retitle_note),
		vow.route("DELETE /notes/:id", delete_note),
	)
}
