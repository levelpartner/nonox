# Repository artwork

`social-preview.svg` is the editable source for the repository's social preview. `social-preview.png` is its 1280 x 640 export, ready for GitHub's Settings > General > Social preview upload.

The artwork uses the project's existing neutral palette and wordmark treatment. It contains no customer data and does not depict an application screen. The README uses the NoNox app icon from `public/nonox-icon.svg` above its title.

`app-vouchers.png` is a screenshot of the vouchers list of the simulated company (`tests/sim/`, built by `npm run sim:build`), in the English interface at 1440 x 900. Every name and amount in it is generated; it contains no customer data. No page links it at the moment. To retake it, open that company's `/bookkeeping` page on a test deployment.

When updating the artwork, keep the SVG and PNG in sync. Render the SVG at its intrinsic size and inspect the exported image before publishing it.
