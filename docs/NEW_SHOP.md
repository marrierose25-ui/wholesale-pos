# A new shop

> An activation code opens a shop's door. It is printed once. Never put it in a
> chat, a commit or a file here.

## 1. Make the code

From `frontend/`. The service key (Supabase dashboard > Settings > API) is read
from the environment, so it is written nowhere.

```powershell
$env:SUPABASE_URL    = "https://<project>.supabase.co"
$env:SUPABASE_SECRET = "<service_role key>"

dart run tools/create_customer.dart --name "Shop Name" --expires never
```

It prints `ACTIVATION_CODE=...`. The code works for any number of devices. With
`--expires 2027-12-31` it stops on that day: sign-in and sync are refused after
it, so choose it with care.

## 2. In the shop

1. Open the app and paste the code.
2. Make the owner account: phone number and a password of at least 12
   characters. Nobody else knows it.
3. **Settings > Cloud Sync** must say it is up to date.
4. Add stores and items, then sell.

Every other device: paste the **same** code, then sign in with the same phone
number and password. It then reads the whole shop.

## 3. Practice

Every shop has a `demo` account. Its password is made for that shop and shown
once, when the owner signs in the first time; the owner can set a new one under
**Users**. Its sales stay out of the reports and the drawer.

For practice that is completely apart, make a second code for a "TRAINING" shop.

## 4. Stop a code

```sql
select c.name, l.expires_at, l.revoked_at, l.created_at
from licenses l join customers c on c.id = l.customer_id
order by l.created_at;

update licenses set revoked_at = now() where activation_code = '<the code>';
```

Its devices stop syncing and the browser refuses it. The shop's data stays.

## 5. First-day problems

| What you see | Do this |
| --- | --- |
| The code is refused | Paste it again; look at `revoked_at` and `expires_at` |
| Cloud Sync says the device is not activated | **Activate this device** in the same row; nothing on the device is lost |
| A second device offers to make an owner | Activate it first, then sign in |
| The browser shows the old version | Close every tab of it and open it again |
| The app on an iPhone has an old icon, or an empty strip at the bottom | Remove it from the home screen, open the page in Safari, Share, Add to Home Screen |
