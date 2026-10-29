# Storefront v2 design

Codex (ChatGPT) made a UI/UX proposal for the customer app on 30 Oct 2026: a 16-page PDF, four screen concepts
(Home, Browse, Product, Bag), a logo, a banner and a social kit. It was built from the real app, and it changed no
app code. Its notes are here as `codex-v2-README.md` and `codex-v2-PROVENANCE.md`.

The full package isn't in the repo, to keep clones small (about 29 MB). It's on the dev PC in
`D:\Vetsra\output\pdf\vestra-redesign-v2` (the PDF, the screen concepts, the before-and-after captures) and
`D:\Vetsra\output\pdf\Vestra-Social-Kit` (poster and icons).

## What's in the app now

Built on `main` in Storefront v2 and the commits after it:

- **Home**: a plain light header (wordmark, delivery time, bag, address), one lead edit, occasions, then products.
  Offers sit after the first two rows. No glow behind the header.
- **Bottom bar**: Home, Explore, Saved, You. The bag strip sits above it and folds away while scrolling down.
  Explore has every section's categories, swipe-to-discover, trends and brands. Saved is the wishlist, with
  Collections one tap away.
- **Browse**: categories as chips over a full-width two-column grid. The side rail is gone.
- **Cards**: one price with the MRP, and "Choose size" (clothes) or "Add" under the details, never on the photo.
  Coupon prices show on the product page and in the bag, not on cards.
- **Product**: size and delivery come before offers, try-on and reactions. The gallery is short enough that the
  sizes and the add button share the first screen. The picked size is raspberry and named on the button.
- **Bag**: items, delivery, try at the door, offers (folded into one row), payment, the total. "Complete your look"
  comes last.
- **Other screens**: no decorative gradients or glows (wallet card, Beta badge, delivered card).

## Where we went our own way

- **Font**: Plus Jakarta Sans for text and headings, picked by the owner after the proposal was written. The
  proposal kept Bricolage Grotesque and Figtree. The wordmark keeps Bricolage Grotesque. Instrument Serif is used
  only for editorial headings, as proposed.
- **Delivery time**: kept large in the header ("12 min", or "Opens 8 AM" / "Busy now"), not a small "Check ETA"
  link. It's the main promise of the app.
- **Text on the rose wash is plum**: raspberry text on the soft-rose colour is 4.18:1, below the 4.5:1 minimum.
- **App icon**: unchanged, as the proposal says. The launcher keeps the original V-dot icon.

## Logo files

In `brand/`: the wordmark, the square raspberry app-style icon, and a transparent V-dot. They follow the existing
V-dot identity, but they are AI-generated PNGs. As the proposal says, draw one approved vector master before
using them on packaging, stores or ads.

Palette (already the app's theme): plum `#24152B`, raspberry `#D6246E`, white, soft rose `#FFF4F8`. Dark mode uses
`#150D19` / `#22172A` with `#FF4F93` actions.
