# Vimperial Estates attendance portal

- `supabase/schema.sql` - run once in Supabase SQL Editor (fresh project).
- `public/` - the website. Edit `public/config.js` with your Project URL and publishable key.
- `wrangler.jsonc` - Cloudflare Workers static hosting.

After creating your own login in Supabase, make it an admin:

    update public.employees set role = 'admin' where email = 'you@example.com';

Reset a forgotten password (SQL Editor):

    update auth.users set encrypted_password = extensions.crypt('NewTempPass123', extensions.gen_salt('bf'))
    where email = 'staff@example.com';

Never commit a secret or service_role key.
