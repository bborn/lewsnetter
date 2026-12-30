import { Application } from "@hotwired/stimulus"
import { controllerDefinitions as bulletTrainControllers } from "@bullet-train/bullet-train"
import { controllerDefinitions as bulletTrainFieldControllers } from "@bullet-train/fields"
import { controllerDefinitions as bulletTrainSortableControllers } from "@bullet-train/bullet-train-sortable"
import ScrollReveal from 'stimulus-scroll-reveal'
import RevealController from 'stimulus-reveal'
import CableReady from 'cable_ready'
import consumer from '../channels/consumer'

// Explicit imports for this app's custom Stimulus controllers.
// We used to rely on `import { context } from './**/*_controller.js'` (an
// esbuild glob plugin), but that pipeline silently emitted an empty bundle
// any time a transitive dep failed to resolve (e.g. easymde missing from
// node_modules), which kept shipping a JS-less app to production. Explicit
// registrations fail loud at build time instead.
import MarkdownEditorController from "./markdown_editor_controller"
import AiDrafterController from "./ai_drafter_controller"
import CampaignPreviewController from "./campaign_preview_controller"
import SubscriberSearchController from "./subscriber_search_controller"
import VariablePickerController from "./variable_picker_controller"
import FocusInViewController from "./focus_in_view_controller"
import CodeEditorController from "./code_editor_controller"
import ClipboardController from "./clipboard_controller"
import AgentChatController from "./agent_chat_controller"
import SegmentsBuilderController from "./segments_builder_controller"
import SesVerifyPollController from "./ses_verify_poll_controller"
import SearchPaletteController from "./search_palette_controller"
import UnsavedCampaignController from "./unsaved_campaign_controller"
import ForgetUnsavedCampaignController from "./forget_unsaved_campaign_controller"
import ReloadController from "./reload_controller"
import EmailFrameController from "./email_frame_controller"
import SignupFormController from "./signup_form_controller"
import ShownForController from "./shown_for_controller"

const application = Application.start()

// In the browser console:
// * Type `window.Stimulus.debug = true` to log actions and lifecycle hooks
//   on subsequent user interactions and Turbo page views.
// * Type `window.Stimulus.router.modulesByIdentifier` for a list of loaded controllers.
// See https://stimulus.hotwired.dev/handbook/installing#debugging
window.Stimulus = application

application.register('reveal', RevealController)
application.register('scroll-reveal', ScrollReveal)

// Bullet Train's controllers come from the gems as an array of
// { identifier, controllerConstructor } pairs. Load them first…
let controllers = overrideByIdentifier([
  ...bulletTrainControllers,
  ...bulletTrainFieldControllers,
  ...bulletTrainSortableControllers,
])

application.load(controllers)

// …then register this app's controllers explicitly so any missing import
// surfaces as a build error rather than a silent dead button.
application.register('markdown-editor', MarkdownEditorController)
application.register('ai-drafter', AiDrafterController)
application.register('campaign-preview', CampaignPreviewController)
application.register('signup-form', SignupFormController)
application.register('shown-for', ShownForController)
application.register('subscriber-search', SubscriberSearchController)
application.register('variable-picker', VariablePickerController)
application.register('focus-in-view', FocusInViewController)
application.register('code-editor', CodeEditorController)
application.register('clipboard', ClipboardController)
application.register('agent-chat', AgentChatController)
application.register('segments-builder', SegmentsBuilderController)
application.register('ses-verify-poll', SesVerifyPollController)
application.register('search-palette', SearchPaletteController)
application.register('unsaved-campaign', UnsavedCampaignController)
application.register('forget-unsaved-campaign', ForgetUnsavedCampaignController)
application.register('reload', ReloadController)
application.register('email-frame', EmailFrameController)

CableReady.initialize({ consumer })

function overrideByIdentifier(controllers) {
  const byIdentifier = {}

  controllers.forEach(item => {
    byIdentifier[item.identifier] = item
  })

  return Object.values(byIdentifier)
}
