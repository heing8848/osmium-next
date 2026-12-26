const modal = document.querySelector('#lightbox');
const modalImage = document.querySelector('#lightbox-image');
const modalTitle = document.querySelector('#lightbox-title');
const closeModal = document.querySelector('[data-close-modal]');

document.querySelectorAll('[data-shot]').forEach((button) => {
  button.addEventListener('click', () => {
    modalImage.src = button.dataset.src;
    modalImage.alt = button.dataset.alt || '';
    modalTitle.textContent = button.dataset.title || '';
    modal.showModal();
  });
});
closeModal.addEventListener('click', () => modal.close());
modal.addEventListener('click', (event) => {
  if (event.target === modal) modal.close();
});

document.querySelectorAll('.fold-option').forEach((button) => {
  button.addEventListener('click', () => {
    document.querySelectorAll('.fold-option').forEach((item) => item.setAttribute('aria-selected', 'false'));
    button.setAttribute('aria-selected', 'true');
    document.querySelector('.fold-device').dataset.mode = button.dataset.mode;
    document.querySelector('[data-fold-label]').textContent = button.dataset.label;
  });
});
