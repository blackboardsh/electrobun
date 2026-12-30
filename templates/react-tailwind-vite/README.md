# React + Tailwind + Vite Electrobun Template

A fast Electrobun desktop app template with React, Tailwind CSS, and Vite for hot module replacement (HMR).

## Getting Started

```bash
# Install dependencies
hutch run install

# Development without HMR (uses bundled assets)
hutch run dev

# Development with HMR (recommended)
hutch run dev:hmr

# Build for production
hutch run build:canary
```

## How HMR Works

When you run `hutch run dev:hmr`:

1. **Vite dev server** starts on `http://localhost:5173` with HMR enabled
2. **Electrobun** starts and detects the running Vite server
3. The app loads from the Vite dev server instead of bundled assets
4. Changes to React components update instantly without full page reload

When you run `hutch run dev` (without HMR):

1. Electrobun starts and loads from `views://mainview/index.html`
2. Vite rebuilds the bundled assets before Electrobun starts

## Project Structure

```
├── src/
│   ├── bun/
│   │   └── index.ts        # Main process (Electrobun/Bun)
│   └── mainview/
│       ├── App.tsx         # React app component
│       ├── main.tsx        # React entry point
│       ├── index.html      # HTML template
│       └── index.css       # Tailwind CSS
├── electrobun.config.ts    # Electrobun configuration
├── vite.config.ts          # Vite configuration
└── package.json
```

## Customizing

- **React components**: Edit files in `src/mainview/`
- **Tailwind theme**: Edit `src/mainview/index.css`
- **Vite settings**: Edit `vite.config.ts`
- **Window settings**: Edit `src/bun/index.ts`
- **App metadata**: Edit `electrobun.config.ts`

## TanStack Router hello world

This two-page example uses the existing Vite, React and Tailwind setup.
Add `"@tanstack/react-router": "1.172.1"` to `dependencies` in `package.json`
and run `hutch run update:lock` to update `hutch.lock`. Replace `src/mainview/App.tsx`
with the following code.

```tsx
import {
  createHashHistory, createRootRoute, createRoute, createRouter,
  Link, Outlet, RouterProvider,
} from "@tanstack/react-router";

const root = createRootRoute({
  component: () => (
    <main className="min-h-screen bg-slate-950 p-10 text-slate-100">
      <nav className="mb-8 flex gap-6 text-teal-300">
        <Link to="/">Home</Link>
        <Link to="/about">About</Link>
      </nav>
      <Outlet />
    </main>
  ),
});

const home = createRoute({
  getParentRoute: () => root,
  path: "/",
  component: () => <h1 className="text-3xl font-bold">Hello, Electrobun!</h1>,
});
const about = createRoute({
  getParentRoute: () => root,
  path: "about",
  component: () => <h1 className="text-3xl font-bold">About this app</h1>,
});

const router = createRouter({
  routeTree: root.addChildren([home, about]),
  history: createHashHistory(),
});

declare module "@tanstack/react-router" {
  interface Register {
    router: typeof router;
  }
}

export default function App() {
  return <RouterProvider router={router} />;
}
```

Run `hutch run dev:hmr` and click **About**. Then stop Vite and run
`hutch run start` to try the bundled files. Click **About** and reload the
webview. The heading should still read **About this app**. Hash history
keeps the page at `views://mainview/index.html#/about`, so reload always
requests the bundled HTML file. Browser history would request a separate
`/about` resource.
