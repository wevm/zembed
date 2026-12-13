// Keep four batches live while replacing 800,000 records. Check both ends of the window.
const windowRows = []
let sum = 0
for (let batch = 0; batch < 160; batch++) {
  const rows = []
  for (let i = 0; i < 5000; i++) rows.push({ id: i, batch, label: 'item' + i })
  windowRows[batch % 4] = rows
  for (const row of rows) sum += row.id + row.batch + row.label.length
}
text(sum + ':' + windowRows[0][0].batch + ':' + windowRows[3][4999].label)
