// Let a script find the custom action it needs by words, as a model with many tools does.
import Zembed

let sandbox = try await Sandbox.create(
  Create(tools: [
    tool("slack")
      .action("list_users", description: "Lists the workspace's users.") { _, _ in ["ada"] }
      .action("post_message", description: "Posts a message to a channel.") { _, _ in "sent" },
    search(),
  ]))

// The script ranks the actions by its words and reads the best one's path.
let result = try await sandbox.js.exec(
  """
  const { items } = await search('post a message')
  text(items[0].path)
  """)
precondition(result.output == [.text("tools.slack.post_message")])
print(result.output)
