/** Run embedded Python over a private input file and a finite stream. @module */
import { Os } from 'zembed/lite'
import { fs, python } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/price': '21' },
  programs: [fs(), python()],
})

const view = os.scope({ permissions: { read: ['/work/price'] } })
const result = await view.py.exec({
  source: `import sys
price = int(open('price').readline())
for quantity in sys.stdin:
    print(price * int(quantity))`,
  stdin: '2\n',
})
console.log(result.stdout.trim())

const echo = await os.py.command({ argv: ['python3', '-c', 'print(input())'], stdin: 'hello\n' })
console.log(echo.stdout.trim())
