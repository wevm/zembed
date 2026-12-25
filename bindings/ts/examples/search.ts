/** Let a script find the custom action it needs by words, as a model with many tools does. @module */
import { Runtime } from 'zembed'
import { search, tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [
    tool({
      actions: {
        list_users: { description: "Lists the workspace's users.", run: () => ['ada'] },
        post_message: { description: 'Posts a message to a channel.', run: () => 'sent' },
      },
      name: 'slack',
    }),
    search(),
  ],
})

// The script ranks the actions by its words and reads the best one's path.
const result = await runtime.js.exec(`
  const { items } = await search('post a message')
  text(items[0].path)
`)
console.log(result.output) // [{ type: 'text', text: 'tools.slack.post_message' }]
