// Calls the harness control daemon (control.mjs). CTRL comes from `maestro -e`,
// CTRL_PATH from the runScript step, e.g. "/mark?name=pre_submit".
var response = http.get(CTRL + CTRL_PATH)
output.ctrl = json(response.body)
