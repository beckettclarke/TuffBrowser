// Inserted in the bookmarks page's closure, alongside its other editing actions.
function editBookmark(item, folder) {
  const editor = $('editor'), form = editor.querySelector('form');
  const name = $('editorName'), address = $('editorAddress'), error = $('editorError');
  const save = editor.querySelector('[type=submit]');
  $('editorHeading').textContent = !item ? 'New folder' : item.folder ? 'Rename folder' : 'Edit bookmark';
  name.value = item ? item.title : 'New Folder';
  address.value = item?.url || '';
  address.parentElement.hidden = !item || item.folder;
  error.textContent = '';
  save.querySelector('span').textContent = item ? 'Save' : 'Create';
  editor.querySelector('[type=button]').onclick = () => editor.close();
  editor.onkeydown = event => event.stopPropagation();
  form.onsubmit = async event => {
    event.preventDefault();
    if (save.disabled) return;
    save.disabled = true;
    try {
      if (item) await send('bm.edit', {id: item.id, title: name.value, url: address.value}, 0);
      else await send('bm.newFolder', {folder, name: name.value}, 0);
      editor.close();
      refresh();
    } catch (e) { error.textContent = e.message; }
    finally { save.disabled = false; }
  };
  editor.showModal();
  name.select();
}
