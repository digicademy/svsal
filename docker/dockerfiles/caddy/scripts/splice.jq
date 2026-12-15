walk(
  if type == "object" and .["@id"]? == "routing_map"
  then .mappings = $routes[0]
  else . end
)
