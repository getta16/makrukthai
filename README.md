# makrukthai.com

หมากรุกไทยบนเว็บ เล่นกับบอท เล่นกับเพื่อนบนเครื่องเดียวกัน หรือเล่นออนไลน์กับผู้เล่นคนอื่นผ่าน Supabase

## ไฟล์
- `index.html` ตัวเกมทั้งหมด (กติกา บอท หน้าเว็บ บัญชี เล่นออนไลน์)
- `pieces/` รูปตัวหมาก
- `config.js` URL และ anon key ของ Supabase (anon key เปิดเผยได้ ข้อมูลถูกป้องกันด้วย RLS)
- `supabase/schema.sql` ตาราง กฎความปลอดภัย และฟังก์ชันฝั่งเซิร์ฟเวอร์ รันครั้งเดียวใน Supabase SQL Editor

## ตั้งค่า Supabase
1. รัน `supabase/schema.sql` ใน SQL Editor
2. ใส่ Project URL และ anon key ใน `config.js`
3. Authentication → URL Configuration: ใส่ URL ของเว็บใน Site URL และ Redirect URLs
4. Authentication → Providers: เปิด Email และ Google
