# TravelNurseMortgage

Flagship landing site for travelnursemortgage.com — travel-nurse home loan lead generation, an AdaptLend service. Teal identity, RetiredRefi architecture.

Static site: `index.html` + `styles.css` + `script.js`. No build step.

## Lead storage

Form inserts into the shared AdaptLend Supabase `leads` table (insert-only RLS, publishable key in `script.js`). Attribution: `matched_product` suffix `— TravelNurseMortgage`. Borrower welcome email goes out via the deployed `send-welcome-sites` edge function.

LO notification + Bonzo: `supabase/lead-notify.sql` adds a trigger on `leads` that emails each new lead to the LO (Resend via pg_net) and POSTs it to the Bonzo event hook. Run it once in the shared project's SQL editor, then set the `resend_api_key` and `bonzo_webhook_url` Vault secrets (instructions in the file). Covers every site sharing the table.

## Deploy

Same GitHub Pages pattern: push, enable Pages from `main` root (CNAME in place), Namecheap DNS (4 GitHub A records + www CNAME), Enforce HTTPS. Point satellites (travelnursehomeloan.com, travelnurseloan.com, nurseheloc.com, nurserefi.com, loansfornurses.com, nursehomeloan.com) here or at adaptlend.com/nurses.html per the portfolio dashboard.

## Compliance notes

- Brand of the AdaptLend service (Honest Casa LLC, NMLS #1566096, DRE #02022356). Confirm DBA requirements with counsel.
- Stipend-counting claims are hedged ("with some lenders, when documented") and the footer carries a not-tax-advice disclaimer for tax-home content — keep both.
