// The owner's manual for Picture Rail. See README.md in this folder.
import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import starlightImageZoom from 'starlight-image-zoom';
import starlightLinksValidator from 'starlight-links-validator';

export default defineConfig({
  // Published as a project site: every address starts with /picture_rail/.
  site: 'https://bbangert.github.io',
  base: '/picture_rail',
  trailingSlash: 'always',
  integrations: [
    starlight({
      title: 'Picture Rail',
      description: "The owner's manual for Picture Rail photo frames.",
      favicon: '/favicon.svg',
      // In reading order. A page has to exist before it is listed here.
      sidebar: [
        {
          label: 'Using the frame',
          items: [
            'using/photo-taps',
            'using/turning-the-frame',
            'using/panel',
            'using/controlling-devices',
            'using/energy',
          ],
        },
        {
          label: 'Photos',
          items: [
            'photos/sources',
            'photos/immich',
            'photos/icloud',
            'photos/lightroom',
            'photos/uploads',
          ],
        },
        {
          label: 'Settings',
          items: [
            'settings/setup',
            'settings/phone-or-computer',
            'settings/wifi',
            'settings/home-assistant',
            'settings/slideshow',
            'settings/screen',
            'settings/panel',
          ],
        },
        {
          label: 'Help',
          items: ['help/updates', 'help/messages', 'help/troubleshooting'],
        },
      ],
      customCss: [
        '@fontsource/antonio/latin-400.css',
        '@fontsource/antonio/latin-700.css',
        './src/styles/manual.css',
      ],
      plugins: [
        // A diagram opens large when tapped. Its long description is for
        // screen readers and is not repeated under the enlarged picture.
        starlightImageZoom({ showCaptions: false }),
        // The build fails on a link to a page or heading that isn't there.
        // The welcome page's cards are checked as well.
        starlightLinksValidator({ components: [['GroupCard', 'href']] }),
      ],
      // The manual has no code in it, so the code-block styling stays out.
      expressiveCode: false,
      // Not set on purpose: editLink, social, credits, lastUpdated. The
      // manual shows no "edit this page", repository or build links.
    }),
  ],
});
