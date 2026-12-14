package odui_app

// Message_Kind selects the native alert's severity icon/style. None matches
// mygo's Dialog.Message default (Type: ""), which shows no icon: the message
// itself is the dialog's bold main instruction.
Message_Kind :: enum u8 { None, Info, Warning, Error }
