# Spec ของ turn

หนึ่ง request คือหนึ่ง turn และผ่านรอยต่อเดียว ไม่ว่าจะมาจาก HTTP, test, story หรือ replay:

```
(state, now, operation, input) -> (status, response, writes)
```

## Contract

`contract.tsp` คือสิ่งที่คนอนุมัติ `./generate` แปลงเป็น `contract.gen.odin` กับ `openapi.json` ทั้งคู่ถูก commit ไว้ แอปจึง build และรันได้โดยไม่มี Node

- ทุก operation มี type ของตัวเอง handler ที่ไม่ตรง type, ใช้สิทธิ์เกิน หรือคืน failure ที่ไม่ได้ประกาศจะ compile ไม่ผ่าน
- ตัวแปลงปฏิเสธทุกอย่างที่ framework ยังทำตามไม่ได้ พร้อมบรรทัดใน `contract.tsp` ดูรายการทั้งหมดใน `hetianxia-tsp/test/refused.tsp`
- `accepted.txt` เก็บ hash ของ contract กับ story ที่คนยอมรับแล้ว `./check` จะบอกถ้าไฟล์ไหนเปลี่ยนไปจากนั้น

## ลำดับ

1. **Match** หา operation จาก method กับ path ถ้าเข้าได้สองตัว ตัวที่มี segment คงที่ก่อนชนะ parameter ไม่พบตอบ 404, path ถูกแต่ method ผิดตอบ 405
2. **Bind** สร้าง input จากที่เดียวต่อหนึ่ง field: path ถ้า pattern มีชื่อนั้น นอกนั้นมาจาก body ของ POST, PUT, PATCH หรือจาก query ของ GET กับ DELETE ค่าต้องตรงกับ type พอดี (`5.0` นับเป็นจำนวนเต็ม 5 เพราะ JSON มีเลขแบบเดียว) ตอบ 400 และจบโดยไม่บันทึกอะไรเมื่อ field ขาด (ยกเว้น `Maybe`), ส่งซ้ำ, ไม่รู้จัก, เป็น `null`, type ผิด, เลขเกินช่วง หรือผิด `rule`
3. **Handler** ถูกเรียกหนึ่งครั้ง สิ่งที่เขียนเก็บไว้ใน turn ของตัวเอง handler เห็นสิ่งที่ตัวเองเพิ่งเขียน ส่วน turn อื่นยังไม่เห็น ถ้าคืน failure ทุกอย่างที่เขียนถูกทิ้ง
4. **Save** บันทึกลงที่เก็บจริงก่อน ถ้าไม่สำเร็จตอบ 503 และ state ยังเหมือนเดิม
5. **Apply** copy สิ่งที่เขียนเข้า memory แล้วส่ง response

Operation ที่มีสิทธิ์เขียนทำทีละหนึ่งตั้งแต่ข้อ 3 ถึง 5 ส่วนที่อ่านอย่างเดียวทำพร้อมกันได้ และไม่รอใคร จะเห็น state ก่อนหน้าไปจนกว่าข้อ 5 จะเสร็จ

## ที่เก็บข้อมูล

ถ้าตั้ง `DATABASE_URL` จะใช้ Postgres ถ้าไม่ตั้งจะใช้ไฟล์ `journal.tsv` handler ไม่เห็นความต่าง

**Postgres** ตารางคือข้อมูลจริง ส่วน memory เป็นสำเนาสำหรับอ่าน

- `@table` ละหนึ่งตาราง field ละหนึ่ง column ใช้ชื่อเดียวกับใน JSON ส่วน list กับ model ข้างในเป็น `jsonb` และเวลาเป็น `timestamptz`
- หนึ่ง turn คือหนึ่ง transaction ที่มีสิ่งที่เขียน, id ที่ใช้ไป (`hetianxia_ids`) และบรรทัด journal (`hetianxia_journal`)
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

ตอบ 500 และทิ้งทุกอย่างที่เขียน เมื่อ `hetianxia.update` row ที่ไม่มี, ค่าเขียนเป็น JSON ไม่ได้ (NaN หรือเวลาหลังปี 9999) หรือ response มี slice ที่ชี้เข้า stack ของ handler เอง

ถ้า index เกินขอบเขต process จะตาย เพราะ Odin ไม่มี recover แต่ journal ได้บรรทัดที่มี status 500 กับ request ต้นเหตุก่อน เปิดใหม่แล้ว state กลับมาครบ และ `replay` ทำให้พังซ้ำได้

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

เอาออกจาก Postgres มา replay:

```
docker compose exec -T db psql -U notes -Atc 'select line from hetianxia_journal order by n' > old.tsv
build/notes replay old.tsv
```

## คำสั่ง

```
./setup                          build compiler ที่ล็อกไว้ (ครั้งแรกครั้งเดียว)
./serve [port]                   เปิด Postgres กับแอปที่ 127.0.0.1 (default 8080)
./generate                       แปลง contract.tsp (ต้องมี Node)
./check [--json]                 ตรวจทั้งหมด 6 ขั้น
./accept                         คนยอมรับ contract กับ story ที่ check รออยู่
build/notes serve [port]         เปิดแอปอย่างเดียว ใช้ DATABASE_URL หรือ journal.tsv
build/notes replay <file>        รัน handler ปัจจุบันกับ journal หรือ story แล้วบอกจุดที่ต่าง
build/notes stories <dir>        รันทุก story และบอกว่าทางไหนยังไม่มี story
./gate/run                       ทำแอปให้พัง 13 แบบ แล้วดูว่า check จับได้ถูกขั้น
./fuzz                           ยิง request ที่สร้างจาก openapi.json ใส่แอปจริง (ต้องมี uv)
```

## สิ่งที่ยังไม่รับประกัน

- แบบไฟล์ไม่มี fsync เครื่องดับอาจเสียบรรทัดท้าย ๆ
- Loop ไม่รู้จบใน handler ทำให้แอปค้าง และ stack overflow ไม่ลง journal สองเรื่องนี้รอ Wasm ส่วน `./check` จับ loop ที่ story ไปถึงได้
- Journal เก็บ input กับ response เป็น text รวมถึงความลับและ row ที่ลบแล้ว
- การเขียนทำทีละหนึ่ง commit จึงเร็วได้เท่าที่ Postgres commit ทีละครั้ง
- `hetianxia.find` ไล่ดูทุก row ในตาราง ยังไม่มี index
