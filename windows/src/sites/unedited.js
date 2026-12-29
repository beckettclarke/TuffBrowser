(() => {
  if (document.designMode === 'on' || document.pictureInPictureElement) return false;
  for (const field of document.querySelectorAll('input, textarea, select, [contenteditable]')) {
    if (field.isContentEditable) return false;
    if (field.disabled || field.readOnly) continue;
    switch (field.type) {
      case 'hidden': case 'button': case 'submit': case 'reset': case 'image': break;
      case 'checkbox': case 'radio':
        if (field.checked !== field.defaultChecked) return false;
        break;
      case 'select-one': case 'select-multiple': {
        const options = Array.from(field.options);
        const implicitFirst = !field.multiple && !options.some(o => o.defaultSelected);
        if (options.some((o,i) => o.selected !== (o.defaultSelected || (implicitFirst && i === 0)))) return false;
        break;
      }
      default:
        if (field.value !== field.defaultValue) return false;
    }
  }
  return true;
})()
