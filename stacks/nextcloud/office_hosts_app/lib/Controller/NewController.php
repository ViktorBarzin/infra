<?php

declare(strict_types=1);

namespace OCA\OfficeHosts\Controller;

use OCP\App\IAppManager;
use OCP\AppFramework\Controller;
use OCP\AppFramework\Http\Attribute\NoAdminRequired;
use OCP\AppFramework\Http\Attribute\NoCSRFRequired;
use OCP\AppFramework\Http\NotFoundResponse;
use OCP\AppFramework\Http\RedirectResponse;
use OCP\AppFramework\Http\Response;
use OCP\Files\File;
use OCP\Files\Folder;
use OCP\Files\IRootFolder;
use OCP\Files\Lock\ILockManager;
use OCP\Files\NotFoundException;
use OCP\IRequest;
use OCP\IURLGenerator;
use OCP\IUserSession;
use OCP\Share\IManager as IShareManager;
use OCP\Share\IShare;
use Psr\Log\LoggerInterface;

/**
 * GET /apps/office_hosts/new?kind=docx|xlsx, where the office hosts' /new
 * redirects (specs/012-office-hosts). It reopens the newest blank file of that
 * kind in the user's Documents folder and moves the older blanks to the trash
 * bin, so repeat visits do not pile up empty files. With no blank file it
 * asks Euro-Office to create one, which picks a free name and opens it.
 *
 * A blank file has the kind's "Untitled" name (with or without " (n)"),
 * contents byte-identical to one of Euro-Office's empty templates, no lock and
 * no share. Euro-Office locks a file while an editor has it open and writes
 * edits back only when the editor closes, so the lock is what keeps an open,
 * typed-in but not yet saved file from counting as blank.
 */
class NewController extends Controller {
    private const DIR = 'Documents';

    /** Kind => the name Euro-Office gives a new file of that kind. */
    private const KINDS = [
        'docx' => 'Untitled document',
        'xlsx' => 'Untitled spreadsheet',
    ];

    private const SHARE_TYPES = [
        IShare::TYPE_USER,
        IShare::TYPE_GROUP,
        IShare::TYPE_LINK,
        IShare::TYPE_EMAIL,
    ];

    public function __construct(
        string $appName,
        IRequest $request,
        private readonly IUserSession $userSession,
        private readonly IRootFolder $rootFolder,
        private readonly IAppManager $appManager,
        private readonly ILockManager $lockManager,
        private readonly IShareManager $shareManager,
        private readonly IURLGenerator $urlGenerator,
        private readonly LoggerInterface $logger,
    ) {
        parent::__construct($appName, $request);
    }

    #[NoAdminRequired]
    #[NoCSRFRequired]
    public function open(string $kind = ''): Response {
        if (!isset(self::KINDS[$kind])) {
            return new NotFoundResponse();
        }
        $uid = $this->userSession->getUser()->getUID();

        $blanks = $this->blanks($uid, $kind);
        $newest = array_shift($blanks);
        foreach ($blanks as $file) {
            $this->logger->info('Moving older blank ' . $file->getPath() . ' to the trash bin');
            $file->delete();
        }

        if ($newest !== null) {
            return new RedirectResponse($this->urlGenerator->linkToRouteAbsolute(
                'eurooffice.editor.index', ['fileId' => $newest->getId()]));
        }
        return new RedirectResponse($this->urlGenerator->linkToRouteAbsolute(
            'eurooffice.editor.create_new',
            ['name' => self::KINDS[$kind] . '.' . $kind, 'dir' => '/' . self::DIR]));
    }

    /** @return list<File> the blank files of $kind, newest first */
    private function blanks(string $uid, string $kind): array {
        try {
            $folder = $this->rootFolder->getUserFolder($uid)->get(self::DIR);
        } catch (NotFoundException) {
            return [];
        }
        if (!$folder instanceof Folder) {
            return [];
        }

        $templates = $this->templateHashes($kind);
        $name = '/^' . preg_quote(self::KINDS[$kind], '/') . '( \(\d+\))?\.' . $kind . '$/';
        $blanks = [];
        foreach ($folder->getDirectoryListing() as $node) {
            if ($node instanceof File
                && preg_match($name, $node->getName()) === 1
                && isset($templates[$node->getSize()])
                && in_array(sha1($node->getContent()), $templates[$node->getSize()], true)
                && !$this->inUse($uid, $node)) {
                $blanks[] = $node;
            }
        }
        usort($blanks, fn (File $a, File $b) => [$b->getMTime(), $b->getId()] <=> [$a->getMTime(), $a->getId()]);
        return $blanks;
    }

    /**
     * Euro-Office's empty templates of $kind, one per language.
     *
     * @return array<int, list<string>> size => sha1 of each template
     */
    private function templateHashes(string $kind): array {
        $dir = $this->appManager->getAppPath('eurooffice') . '/assets/document-templates/new';
        $hashes = [];
        foreach (glob($dir . '/*/new.' . $kind) ?: [] as $path) {
            $hashes[filesize($path)][] = sha1_file($path);
        }
        return $hashes;
    }

    private function inUse(string $uid, File $file): bool {
        if ($this->lockManager->isLockProviderAvailable()
            && $this->lockManager->getLocks($file->getId()) !== []) {
            return true;
        }
        foreach (self::SHARE_TYPES as $type) {
            if ($this->shareManager->getSharesBy($uid, $type, $file, false, 1) !== []) {
                return true;
            }
        }
        return false;
    }
}
