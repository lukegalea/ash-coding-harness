def render(template, values):
    """Replace each {key} in template with the value stored under key."""
    out = template
    for key, value in values.items():
        out = out.replace("{" + key + "}", str(value))
    return out
