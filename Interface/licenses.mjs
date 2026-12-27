import { readdir, readFile } from 'node:fs/promises'
import { dirname, join, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = dirname(fileURLToPath(import.meta.url))
const read = (dir, name) => readFile(join(dir, name), 'utf8')

// Resolve the innermost package, including scoped and nested dependencies.
function packageRoot(input) {
  const parts = resolve(root, input).split(sep)
  const index = parts.lastIndexOf('node_modules')
  if (index < 0) return null
  const end = index + (parts[index + 1].startsWith('@') ? 3 : 2)
  return parts.slice(0, end).join(sep)
}

export async function notices(inputs) {
  const vendor = root
  const revision = 'shadcn CLI 4.24.1 | https://liquidglass.onemorethink.dev/llms.txt'
  const sections = [
    '第三方组件及许可声明',
    [
      'Liquid Glass',
      'https://github.com/bilalgursen/liquid-glass',
      'Revision ' + revision,
      '',
      await read(vendor, 'LiquidGlass-LICENSE'),
    ].join('\n'),
  ]

  sections.push('Unsplash · https://unsplash.com/license\n'+(await read(root,'photos.txt')).replace(/ /g,' https://images.unsplash.com/photo-'))
  // The stylesheet is compiled separately and never appears in the JS metafile.
  const dirs = new Set([join(root, 'node_modules', 'tailwindcss')])
  for (const input of inputs) {
    const dir = packageRoot(input)
    if (dir) dirs.add(dir)
  }

  // Preserve full license/notice texts and associate identical texts with all owners.
  const byText = new Map()
  for (const dir of [...dirs].sort()) {
    const { name, version } = JSON.parse(await read(dir, 'package.json'))
    const id = name + '@' + version
    const files = (await readdir(dir)).sort()
    const licenses = files.filter(file => /^(?:licen[cs]e|copying)(?:[.-].+)?$/i.test(file))
    if (!licenses.length) throw new Error('Missing license text for ' + id)
    const extra = files.filter(file => /^notice(?:[.-].+)?$/i.test(file))
    for (const file of [...licenses, ...extra]) {
      const text = await read(dir, file)
      if (!text.trim()) throw new Error('Empty notice in ' + join(dir, file))
      if (!byText.has(text)) byText.set(text, new Set())
      byText.get(text).add(id)
    }
  }
  for (const [text, owners] of byText) {
    sections.push([...owners].sort().join('\n') + '\n\n' + text)
  }
  return sections.join('\n' + '─'.repeat(60) + '\n\n') + '\n'
}
