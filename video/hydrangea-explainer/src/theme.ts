// Tokens lifted from website/technologies/hydrangea.html so the video and the page read as one.
export const color = {
  ink: '#181520',
  inkSoft: '#5b5560',
  inkFaint: '#8b8590',
  paper: '#faf7f3',
  panel: '#fffdfb',
  panel2: '#f3ede6',
  line: '#e6ded4',
  line2: '#efe9e1',
  blue: '#5e9bd8',
  pink: '#db5f97',
  magenta: '#c264ad',
  rust: '#c47e69',
  green: '#5fa775',
  amber: '#d7a23f',
  accent: '#7f92de',
  accentDeep: '#5a6fc4',
} as const;

// The Nucleic mark's three orbit strokes.
export const orbit = {blue: '#7AA7DD', pink: '#DF619B', rust: '#C5826F'} as const;

export const gradientText = `linear-gradient(100deg, ${color.rust}, ${color.pink} 45%, ${color.magenta} 70%, ${color.blue})`;

export const font = {
  sans: '"Hanken Grotesk", -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif',
  mono: '"Spline Sans Mono", ui-monospace, SFMono-Regular, Menlo, monospace',
} as const;

export const FPS = 30;
