import json
text = '[' + '{"label":"monthly operating costs","value":37},' * 255 + 'null]'
expected = '[' + '{"label": "monthly operating costs", "value": 37}, ' * 255 + 'null]'
print(json.dumps(json.loads(text)) == expected)
