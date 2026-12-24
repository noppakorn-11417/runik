# Spec ของ turn

หนึ่ง request คือหนึ่ง turn และผ่านรอยต่อเดียว ไม่ว่าจะมาจาก HTTP, test, story หรือ replay:

```
(state, now, operation, input) -> (status, response, writes)
```

## Contract

`contract.tsp` คือสิ่งที่คนอนุมัติ `./generate` แปลงเป็น `contract.gen.odin` กับ `openapi.json` ทั้งคู่ถูก commit ไว้ แอปจึง build และรันได้โดยไม่มี Node

- ทุก operation มี type ของตัวเอง handler ที่ไม่ตรง type, ใช้สิทธิ์เกิน หรือคืน failure ที่ไม่ได้ประกาศจะ compile ไม่ผ่าน
- id ของแต่ละตารางเป็นคนละ type (`Note_Id`) ใช้ผิดตารางจะ compile ไม่ผ่าน ใน contract เขียนว่า `Note.id` ส่วน `Id` เฉย ๆ ใช้ได้เฉพาะ field `id` ของตารางเอง
- ตัวแปลงปฏิเสธทุกอย่างที่ framework ยังทำตามไม่ได้ พร้อมบรรทัดใน `contract.tsp` ดูรายการทั้งหมดใน `hetianxia-tsp/test/refused.tsp`
- `accepted.txt` เก็บ hash ของ contract กับ story ที่คนยอมรับแล้ว `./check` จะบอกถ้าไฟล์ไหนเปลี่ยนไปจากนั้น

## ลำดับ

1. **Match** หา operation จาก method กับ path ถ้าเข้าได้สองตัว ตัวที่มี segment คงที่ก่อนชนะ parameter ไม่พบตอบ 404, path ถูกแต่ method ผิดตอบ 405
2. **Bind** สร้าง input จากที่เดียวต่อหนึ่ง field: path ถ้า pattern มีชื่อนั้น นอกนั้นมาจาก body ของ POST, PUT, PATCH หรือจาก query ของ GET กับ DELETE ค่าต้องตรงกับ type พอดี (`5.0` นับเป็นจำนวนเต็ม 5 เพราะ JSON มีเลขแบบเดียว) field ที่ client ไม่ได้ส่งแต่มีค่าเริ่มต้นใน contract (`limit?: int32 = 50`) ได้ค่านั้น handler, journal และ replay จึงเห็นค่าที่ใช้จริง ตอบ 400 และจบโดยไม่บันทึกอะไรเมื่อ field ขาด (ยกเว้น `Maybe`), ส่งซ้ำ, ไม่รู้จัก, เป็น `null`, type ผิด, เลขเกินช่วง หรือผิด `rule`
3. **Handler** ถูกเรียกหนึ่งครั้งใน sandbox ที่ไม่มีอะไรเหลือจาก turn ก่อน สิ่งที่เขียนเก็บไว้ใน turn ของตัวเอง handler เห็นสิ่งที่ตัวเองเพิ่งเขียน ส่วน turn อื่นยังไม่เห็น ถ้าคืน failure ทุกอย่างที่เขียนถูกทิ้ง
4. **Save** บันทึกลงที่เก็บจริงก่อน ถ้าไม่สำเร็จตอบ 503 และ state ยังเหมือนเดิม
5. **Apply** copy สิ่งที่เขียนเข้า memory แล้วส่ง response

Operation ที่มีสิทธิ์เขียนรัน handler ทีละหนึ่ง แต่บันทึกรวมกันเป็นชุด: request ที่เข้ามาระหว่างที่ชุดก่อนหน้ากำลังบันทึกจะรออยู่ แล้วถูกรันเรียงกันเป็นชุดถัดไป แต่ละตัวเห็นสิ่งที่ตัวก่อนหน้าในชุดเขียนไว้ ทั้งชุดลงที่เก็บพร้อมกัน และไม่มีใครได้คำตอบหรืออ่านเห็นก่อนนั้น request ที่มาคนเดียวไม่ต้องรอใคร ชุดหนึ่งรันไม่เกินราว 5 ms ถ้า handler ตัวไหนช้ากว่านั้น ตัวที่เหลือไปอยู่ชุดถัดไป ([ADR 3](docs/adr/0003-writes-are-saved-together.md))

ส่วนที่อ่านอย่างเดียวทำพร้อมกันได้ และไม่รอการบันทึกในข้อ 4 จะเห็น state ก่อนหน้าไปจนกว่าข้อ 5 จะเสร็จ ช่วงที่ต้องรอกันมีแค่ข้อ 5 ซึ่งรอให้การอ่านที่ทำอยู่จบก่อน และให้การอ่านที่มาทีหลังรอ

## Sandbox

`./release` compile handler เป็น module ของ WebAssembly แล้วฝังไว้ในโปรแกรม handler รันอยู่ในนั้น ส่วนโปรแกรมที่ build ธรรมดารัน handler ตรง ๆ มีไว้ debug กับใช้ AddressSanitizer ไฟล์ handler เป็นไฟล์เดียวกัน และ `./check` รันทุก story ทั้งสองแบบ ต่างกันแม้ช่องเดียวคือไม่ผ่าน

- Instance ถูกใช้ซ้ำ แต่หลังจบทุก turn แอปคืน memory ให้เหมือนตอนเปิดใหม่: stack, ข้อมูลของ module และทุก byte ที่แจกให้ turn นั้น ตัวแปร global จึงไม่ข้าม request ส่วน instance ที่ turn พัง หรือแจกไปเกิน 1 MB ถูกทิ้ง
- ที่ไม่ได้ล้างคือ memory ที่ไม่เคยแจก handler ที่ผ่าน lint เขียนลงไปไม่ได้ แต่ module ที่สร้างเองทำได้ จึงใช้เฉพาะ module จาก `./release`
- Module ติดต่อข้างนอกได้สองทาง คือ `ask` ถามหรือสั่งที่เก็บข้อมูล กับ `take` รับคำตอบ จึงเปิดไฟล์ ต่อ network หรืออ่านนาฬิกาเองไม่ได้ module ที่ขออย่างอื่นจะเปิดไม่ขึ้น
- ทุกคำถามถูกเทียบกับสิทธิ์ใน contract อีกครั้งตอนรัน และทุก pointer ที่ออกมาต้องชี้อยู่ใน memory ของ module
- ตอนเปิด แอปเทียบ contract ของตัวเองกับของ module (table, operation และการวาง type ใน memory) ถ้าไม่ตรงจะไม่ยอมเปิด

เพดานของหนึ่ง turn ถ้าเกินได้ 500 และเมื่อ operation ไหนใช้เกินครึ่งของเพดานเป็นครั้งแรก แอปจะเตือนทาง stderr:

| อะไร | เท่าไร |
|---|---|
| งาน | 200 ล้านคำสั่ง (ราว 0.1 วินาที) และการถามที่เก็บข้อมูลคิดเพิ่ม 200 ต่อคำถาม, 2,000 ต่อการเขียน, 20 ต่อ row ที่ `find` ดู, 1 ต่อ 8 byte ที่ได้มา |
| Memory | 16 MB รวม stack 64 KB |
| ข้อมูลที่อ่าน | 16 MB |
| ข้อมูลที่เขียนรวมกับคำตอบ | 16 MB |

ตอนนี้เลือกความปลอดภัยก่อนความเร็ว ต่อไปตั้งใจจะทำแบบ Odin ล้วนที่กันได้เท่ากันโดยไม่ต้องมี WebAssembly เหตุผลและเงื่อนไขก่อนเปลี่ยนอยู่ใน [ADR 1](docs/adr/0001-handlers-in-webassembly.md) ส่วนเรื่องใช้ instance ซ้ำกับตัวเลขล่าสุดอยู่ใน [ADR 2](docs/adr/0002-instances-are-used-again.md)

## ที่เก็บข้อมูล

ถ้าตั้ง `DATABASE_URL` จะใช้ Postgres ถ้าไม่ตั้งจะใช้ไฟล์ `journal.tsv` handler ไม่เห็นความต่าง

**Postgres** ตารางคือข้อมูลจริง ส่วน memory เป็นสำเนาสำหรับอ่าน

- `@table` ละหนึ่งตาราง field ละหนึ่ง column ใช้ชื่อเดียวกับใน JSON ส่วน list กับ model ข้างในเป็น `jsonb` และเวลาเป็น `timestamptz`
- หนึ่งชุดคือหนึ่ง transaction ที่มีสิ่งที่เขียน, id ที่ใช้ไป (`hetianxia_ids`) และบรรทัด journal (`hetianxia_journal`) ถ้า Postgres ปฏิเสธทั้งชุด แต่ละ turn จะถูกรันใหม่ทีละตัว ตัวที่เป็นต้นเหตุเท่านั้นที่ได้ 503
- `hetianxia_journal` เก็บเฉพาะ operation ที่มีสิทธิ์เขียนกับ turn ที่พัง การอ่านปกติไม่ลง
- เปิดได้ทีละแอปต่อหนึ่ง database แอปที่สองจะไม่ยอมเปิด
- ถ้า connection หลุด ยังอ่านได้ การเขียนตอบ 503 แล้วการเขียนครั้งถัดไปจะต่อใหม่และโหลดทุกตารางใหม่ เพราะ commit สุดท้ายอาจสำเร็จโดยที่คำตอบหายไป
- Field ใหม่ที่ไม่บังคับ (`?`) ได้ column ใหม่เอง ถ้าเพิ่ม field บังคับในตารางที่มี row อยู่แล้ว หรือลบ เปลี่ยนชื่อ เปลี่ยน type ของ field แอปจะไม่ยอมเปิดจนกว่าคนจะจัดการ column นั้น
- อย่าแก้ตารางตรง ๆ ระหว่างแอปเปิดอยู่ เพราะ memory จะไม่รู้

**ไฟล์** ตอนเปิดจะลงสิ่งที่เคยเขียนตามลำดับในไฟล์โดยไม่รัน handler ลงทุก turn รวมการอ่าน บรรทัดสุดท้ายที่เขียนไม่จบถูกตัดทิ้ง บรรทัดอื่นที่อ่านไม่ได้ทำให้แอปไม่ยอมเปิด

## การรับประกัน

| เรื่อง | ความหมาย |
|---|---|
| Atomicity | สิ่งที่ turn เขียนลงทั้งหมดหรือไม่ลงเลย |
| Isolation | turn ที่เขียนทำทีละหนึ่ง turn อื่นไม่เห็น state ครึ่งเดียว |
| Durability | ตอบ 200 แล้วแปลว่าบันทึกแล้ว process ตายไม่เสีย |
| Order | บรรทัดใน journal เรียงตามลำดับที่ลงจริง |
| Id | id ของ row ที่เคยบันทึกไม่ถูกใช้ซ้ำ แม้ row นั้นถูกลบ |
| Replay | input กับเวลาที่บันทึกไว้ทำให้ handler เดิมตอบเหมือนเดิม |

## Handler ที่ทำผิดกติกา

ตอบ 500 และทิ้งทุกอย่างที่เขียน เมื่อ `hetianxia.update` row ที่ไม่มี, ค่าที่เขียนแล้วอ่านกลับไม่ได้ (NaN, เวลาหลังปี 9999, enum ที่ไม่มีชื่อ, ข้อความที่ไม่ใช่ UTF-8 หรือมีอักขระศูนย์) หรือ response มี slice ที่ชี้เข้า stack ของ handler เอง

ใน sandbox เรื่องต่อไปนี้ก็ได้ 500 แบบเดียวกัน และ request อื่นไม่กระทบ: index เกินขอบเขต, หารด้วยศูนย์, loop ไม่จบ, เรียกตัวเองไม่จบ และใช้เกินเพดาน สาเหตุกับที่เกิดเหตุออกทาง stderr พร้อมเวลาที่ตรงกับบรรทัดใน journal ซึ่งมี request ต้นเหตุ

ถ้าไม่มี sandbox index เกินขอบเขตทำให้ process ตาย เพราะ Odin ไม่มี recover แต่ journal ได้บรรทัดที่มี status 500 ก่อน เปิดใหม่แล้ว state กลับมาครบ และ `replay` ทำให้พังซ้ำได้

## Journal และ story

หนึ่งบรรทัดต่อ turn เจ็ดช่อง คั่นด้วย tab รูปแบบเดียวกันทั้งในไฟล์, ใน `hetianxia_journal` และใน story:

```
time  caller  operation  input  status  response  writes
2026-12-23T09:00:02.000Z  -  PATCH /notes/:id  {"id":2,"title":"six eggs"}  200  {"id":2,...}  [["put","notes",{"id":2,...}]]
```

- ช่องที่ไม่มีอะไรเป็น `-` ตอนนี้ยังไม่มี login ช่อง caller จึงเป็น `-` เสมอ
- `writes` คือสิ่งที่เขียนตามลำดับ: `["put", ตาราง, row]` หรือ `["drop", ตาราง, id]`
- Story เริ่มจากที่เก็บว่าง ใส่ `?` ในช่อง `writes` ได้ถ้าไม่ต้องการระบุ และมีบรรทัดว่างกับบรรทัดที่ขึ้นต้นด้วย `#` ได้
- JSON ใน story จะมีช่องว่างหรือเรียง field แบบไหนก็ได้

ขั้น `caught` ของ `./check` ดูว่า story จับ handler ที่ผิดได้ไหม: เขียนสำเนาของ handler ที่มีความผิดเล็กๆ ทุกแบบที่ทำได้ในที่เดียว เปิดทีละข้อ แล้วรัน story ข้อที่ไม่มี story ไหนจับได้ต้องมี story เพิ่ม หรือมีเหตุผลอยู่ใน `<app>/uncaught.txt` ซึ่งคนต้องยอมรับด้วย `./accept` สำเนานี้ไม่อยู่ในโปรแกรมที่ `./release` สร้าง ([ADR 4](docs/adr/0004-stories-are-tried-on-wrong-handlers.md))

เอาออกจาก Postgres มา replay:

```
docker compose exec -T db psql -U notes -Atc 'select line from hetianxia_journal order by n' > old.tsv
build/notes replay old.tsv
```

## คำสั่ง

```
./setup                          build compiler ที่ล็อกไว้ และโหลด wasmtime (ครั้งแรกครั้งเดียว)
./serve [port]                   เปิด Postgres กับแอปที่ 127.0.0.1 (default 8080)
./release [app]                  build โปรแกรมสำหรับ production ที่รัน handler ใน sandbox
./generate                       แปลง contract.tsp (ต้องมี Node)
./check [--json]                 ตรวจทั้งหมด 7 ขั้น
./accept                         คนยอมรับ contract กับ story ที่ check รออยู่
build/notes_release serve [port] เปิดแอปอย่างเดียว ใช้ DATABASE_URL หรือ journal.tsv
build/notes replay <file>        รัน handler ปัจจุบันกับ journal หรือ story แล้วบอกจุดที่ต่าง
build/notes stories <dir>        รันทุก story และบอกว่าทางไหนยังไม่มี story
./gate/run                       ทำแอปให้พัง 19 แบบ แล้วดูว่า check จับได้ถูกขั้น
./fuzz                           ยิง request ที่สร้างจาก openapi.json ใส่แอปใน sandbox แล้ว replay แบบไม่มี sandbox (ต้องมี uv)
```

`build/notes` ที่ `./check` สร้างไว้ไม่มี sandbox จึงไม่ยอม `serve` นอกจากจะสั่งตรงๆ ว่า `serve --native` ซึ่งมีไว้วัดความเร็วหรือ debug ส่วน `build/notes_release` ที่ `./release` สร้างมี sandbox คำสั่งอื่นใช้ได้เหมือนกันทั้งคู่

## สิ่งที่ยังไม่รับประกัน

- แบบไฟล์ไม่มี fsync เครื่องดับอาจเสียบรรทัดท้าย ๆ
- Sandbox กันได้แค่ handler ถ้า framework เองมี bug แอปยังดับได้
- Operation ที่อ่านทั้งตารางเริ่มได้ 500 เมื่อข้อมูลโตเกินเพดาน ต้องแบ่งหน้าใน contract
- Journal เก็บ input กับ response เป็น text รวมถึงความลับและ row ที่ลบแล้ว
- การเขียนทำทีละหนึ่ง commit จึงเร็วได้เท่าที่ Postgres commit ทีละครั้ง
- `hetianxia.find` ไล่ดูทุก row ในตาราง ยังไม่มี index
