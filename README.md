# Hetianxia

> [!WARNING]
> **Early development.** ยังไม่มี release, API เปลี่ยนได้ทุกวัน และยังไม่ควรใช้กับงานจริง

*An early-stage web framework for [Odin](https://odin-lang.org), made so that AI agents write the features and people review what they promise. Not ready for production. The docs are in Thai.*

Web framework สำหรับภาษา Odin ที่ออกแบบให้ AI เขียน feature แล้วคนตรวจได้เร็ว คนอ่านแค่สองอย่าง คือ endpoint ทำอะไรได้บ้าง กับตัวอย่างที่มันตอบจริง ที่เหลือให้ `./check` ตรวจ

Hetianxia เป็นชื่อชั่วคราว ในโค้ด package ยังชื่อ `vow`

## หน้าตาโค้ด

Handler เป็น procedure ธรรมดาที่ไม่รู้จัก HTTP หรือ database สิ่งที่มันขอและสิ่งที่มันเปลี่ยนอยู่ใน signature ทั้งหมด

```odin
Note  :: struct {id: vow.Id, title: string, body: string}
Draft :: struct {title: string `rule:"required max=80"`, body: Maybe(string)}

create_note :: proc(draft: Draft, fresh: vow.Fresh(Note)) -> (Note, vow.Put(Note)) {
	note := Note{fresh.id, draft.title, draft.body.? or_else ""}
	return note, {note}
}
```

```odin
vow.route("POST /notes", create_note)
```

## ทำอะไรได้แล้ว

- **อ่าน request แบบเข้ม** field ที่ขาด, type ผิด หรือเลขเกินช่วงได้ 400 ก่อนถึง handler
- **เก็บข้อมูลใน Postgres** หนึ่ง request คือหนึ่ง transaction และอ่านจาก memory จึงไม่ต้องรอ database
- **Journal** จดทุก request ที่เปลี่ยนข้อมูล เอากลับมารันกับโค้ดปัจจุบันเพื่อดูว่าคำตอบเปลี่ยนไหม
- **`./check`** คำสั่งเดียวตรวจ lint, compile, test, AddressSanitizer และบอกว่าอะไรรอให้คนยอมรับ

## ยังทำไม่ได้

- Login และสิทธิ์ของผู้ใช้
- HTTPS ต้องมี proxy เช่น Caddy อยู่ข้างหน้า
- เรียก service ภายนอก, อัปโหลดไฟล์ และ WebSocket
- Handler ที่อ่านเกินขอบเขตของ slice ยังทำให้แอปดับทั้งตัว ข้อมูลไม่หาย แต่ต้องเปิดใหม่
- รันได้ทีละหนึ่งแอปต่อหนึ่ง database และข้อมูลทั้งหมดต้องพอดีกับ memory

## ลองรัน

ทดสอบบน macOS ที่เป็น Apple silicon เท่านั้น ต้องมี Docker กับ Homebrew

```sh
brew install llvm@22 libpq
git clone https://github.com/noppakorn-11417/Hetianxia.git
cd Hetianxia
./setup      # build compiler ของ Odin รุ่นที่ล็อกไว้ ทำครั้งเดียว
./serve      # เปิด Postgres กับแอปตัวอย่างที่ http://127.0.0.1:8080
```

```sh
curl -X POST 127.0.0.1:8080/notes -d '{"title":"ซื้อไข่"}'
curl 127.0.0.1:8080/notes
```

## แผน

| ช่วง | เรื่อง | สถานะ |
|---|---|---|
| Phase 0 | Handler, journal, คำสั่งตรวจ และ Postgres | เสร็จ |
| Phase 1 | เขียน contract ด้วย TypeSpec แล้วสร้างโค้ดกับ OpenAPI จากมัน | กำลังทำ |
| Phase 3 | รัน handler ใน WebAssembly ให้ตัวที่พังกระทบแค่ request ของตัวเอง | ถัดไป |
| Phase 2 | ผู้ใช้, เจ้าของข้อมูล และการเรียก service ภายนอก | หลังจากนั้น |

## เอกสาร

- [SPEC.md](SPEC.md) หนึ่ง request ผ่านอะไรบ้าง และรับประกันอะไร
- [AGENTS.md](AGENTS.md) วิธีเพิ่ม feature สำหรับ AI agent

## License

[MIT](LICENSE)
