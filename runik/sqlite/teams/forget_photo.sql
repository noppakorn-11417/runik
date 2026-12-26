-- Takes the photo of note ?1 away, without reading it.
delete from photos
where note = ?1
