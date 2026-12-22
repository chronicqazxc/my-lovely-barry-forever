# Barry, Forever

Memorial site for Barry, a female Jack Russell Terrier (2011-08-20 – 2026-10-04).

https://barry.waynehsiao.app

## License

The code is released under the [MIT License](LICENSE). Barry's photos and the texts written for her are not part of this license.

## Maintenance

The site runs on Google Cloud Run. Deploy, backup, restore, cost and limits: [deploy/README.md](deploy/README.md).

Local run (Node 22+): `npm install`, then `ADMIN_PASSWORD=pw npm run dev` and open http://localhost:3000 (admin: `/admin/`).

**Warning:** do not delete the Google Cloud project `mahjong-game-506308`. It holds the DNS of this site.
