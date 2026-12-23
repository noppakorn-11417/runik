# Spec ของ turn

ทุก request คือหนึ่ง turn และผ่านรอยต่อเดียว ไม่ว่าจะมาจาก HTTP, test, ตัวอย่าง หรือ replay:

```
(state, route, request, inputs) -> (status, response, effects)
```

## ลำดับ

1. **Match** หา route จาก method กับ path ถ้าเข้าได้สอง route ตัวที่มี segment คงที่ก่อนชนะ parameter ไม่พบตอบ 404, path ถูกแต่ method ผิดตอบ 405
2. **Bind** เติม request struct จากที่เดียวต่อหนึ่ง field: path ถ้า pattern มีชื่อนั้น นอกนั้นมาจาก body ของ POST, PUT, PATCH หรือจาก query ของ method อื่น ค่าต้องตรงกับ type พอดี ตอบ 400 และจบโดยไม่บันทึกอะไรเมื่อ field ขาด (ยกเว้น `Maybe`), ส่งซ้ำ, ไม่รู้จัก, เป็น `null`, type ผิด, เลขเกินช่วง หรือผิด `rule`
3. **Inputs** framework เลือกค่าที่ handler ขอแต่ไม่ได้อยู่ใน request ตอนนี้มีแค่ id จาก `vow.Fresh`
4. **Handler** ถูกเรียกหนึ่งครั้ง อ่านจาก memory และได้แต่สำเนา ถ้าคืน refusal จะตอบตาม status ของมันและทิ้ง effect ทั้งหมด
5. **Save** บันทึกลงที่เก็บจริงก่อน ถ้าไม่สำเร็จตอบ 503 และ state ยังเหมือนเดิม
6. **Apply** copy effect เข้า memory แล้วส่ง response

Turn ที่ signature มี effect ทำทีละหนึ่งตั้งแต่ข้อ 3 ถึง 6 ส่วน turn ที่อ่านอย่างเดียวทำพร้อมกันได้ และไม่รอข้อ 5 ของใคร จะเห็น state ก่อนหน้าไปจนกว่าข้อ 6 จะเสร็จ

## ที่เก็บข้อมูล

ถ้าตั้ง `DATABASE_URL` จะใช้ Postgres ถ้าไม่ตั้งจะใช้ไฟล์ `journal.tsv` handler ไม่เห็นความต่าง

**Postgres** ตารางคือข้อมูลจริง ส่วน memory เป็นสำเนาสำหรับอ่าน

- Row type ละหนึ่งตาราง field ละหนึ่ง column เช่น `Note` อยู่ในตาราง `note` ส่วน slice กับ struct เป็น `jsonb`
- หนึ่ง turn คือหนึ่ง transaction ที่มี effect, id ที่ใช้ไป (`vow_ids`) และบรรทัด journal (`vow_journal`)
- `vow_journal` เก็บเฉพาะ turn ของ handler ที่มี effect กับ turn ที่พัง การอ่านปกติไม่ลง
- เปิดได้ทีละแอปต่อหนึ่ง database แอปที่สองจะไม่ยอมเปิด
- ถ้า connection หลุด ยังอ่านได้ การเขียนตอบ 503 แล้วการเขียนครั้งถัดไปจะต่อใหม่และโหลดทุกตารางใหม่ เพราะ commit สุดท้ายอาจสำเร็จโดยที่คำตอบหายไป
- Field ใหม่ที่เป็น `Maybe` ได้ column ใหม่เอง ถ้าเพิ่ม field ที่ต้องมีค่าในตารางที่มี row อยู่แล้ว หรือลบ เปลี่ยนชื่อ เปลี่ยน type ของ field แอปจะไม่ยอมเปิดจนกว่าคนจะจัดการ column นั้น
- อย่าแก้ตารางตรง ๆ ระหว่างแอปเปิดอยู่ เพราะ memory จะไม่รู้

**ไฟล์** ตอนเปิดจะลง effect ตามลำดับในไฟล์โดยไม่รัน handler ลงทุก turn รวมการอ่าน บรรทัดสุดท้ายที่เขียนไม่จบถูกตัดทิ้ง บรรทัดอื่นที่อ่านไม่ได้ทำให้แอปไม่ยอมเปิด

## การรับประกัน

| เรื่อง | ความหมาย |
|---|---|
| Atomicity | effect ของ turn ลงทั้งหมดหรือไม่ลงเลย |
| Isolation | turn ที่เขียนทำทีละหนึ่ง turn ที่อ่านไม่เห็น state ครึ่งเดียว |
| Durability | ตอบ 200 แล้วแปลว่าบันทึกแล้ว process ตายไม่เสีย |
| Order | บรรทัดใน journal เรียงตามลำดับที่ effect ลง |
| Fresh | id ที่แจกแล้วไม่ถูกแจกซ้ำ แม้ turn นั้นจะถูกปฏิเสธหรือ row ถูกลบ |
| Replay | request กับ inputs ที่บันทึกไว้ทำให้ handler เดิมตอบเหมือนเดิม |

## Handler ที่ทำผิดกติกา

ตอบ 500 และทิ้ง effect ทั้งหมด เมื่อ `Put` ไม่มี id, ค่าเขียนเป็น JSON ไม่ได้ (NaN) หรือ result มี slice ที่ชี้เข้า stack ของ handler เอง

ถ้า index เกินขอบเขต process จะตาย เพราะ Odin ไม่มี recover แต่ journal ได้บรรทัดที่มี status 500 กับ request ต้นเหตุก่อน เปิดใหม่แล้ว state กลับมาครบ และ `replay` ทำให้พังซ้ำได้

## Journal

หนึ่งบรรทัดต่อ turn คั่นด้วย tab รูปแบบเดียวกันทั้งในไฟล์และใน `vow_journal`:

```
route  request  inputs  status  response  effect  effect ...
PATCH /notes/:id  {"id":2,"title":"six eggs"}  {}  200  {"id":2,...}  put Note {"id":2,...}
```

เอาออกจาก Postgres มา replay:

```
docker compose exec -T db psql -U notes -Atc 'select line from vow_journal order by n' > old.tsv
build/notes replay old.tsv
```

## คำสั่ง

```
./setup                          build compiler ที่ pin ไว้ (ครั้งแรกครั้งเดียว)
./serve [port]                   เปิด Postgres กับแอปที่ 127.0.0.1 (default 8080)
./check                          ตรวจทั้งหมด 6 ขั้น
./accept                         คนยอมรับสิ่งที่ check รออยู่
build/notes serve [port]         เปิดแอปอย่างเดียว ใช้ DATABASE_URL หรือ journal.tsv
build/notes replay <journal>     รัน handler ปัจจุบันกับ request ที่เคยเกิดจริง
./gate/run                       ทำ app ให้พัง 7 แบบ แล้วดูว่า check จับได้ถูกขั้น
./spikes/flow/run                การทดลอง flow ที่ต้องรอของภายนอก
```

## สิ่งที่ยังไม่รับประกัน

- แบบไฟล์ไม่มี fsync เครื่องดับอาจเสียบรรทัดท้าย ๆ
- Loop ไม่รู้จบใน handler ทำให้แอปค้าง และ stack overflow ไม่ลง journal สองเรื่องนี้รอ Wasm
- Journal เก็บ request กับ response เป็น text รวมถึงความลับและ row ที่ลบแล้ว
- การเขียนทำทีละหนึ่ง commit จึงเร็วได้เท่าที่ Postgres commit ทีละครั้ง
