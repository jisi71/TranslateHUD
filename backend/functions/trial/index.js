'use strict'

// The only deployable unit is the verified ZIP. Never fall back to a different
// worktree, the file ledger, or an implicit default cloud environment.
const { main } = require('./src/cloudEntry')

exports.main = async function account(event = {}) {
  if (process.env.TRIAL_STORE !== 'cloudbase' || !process.env.CLOUDBASE_ENV_ID) {
    throw new Error('The account service requires an explicit CloudBase ledger')
  }
  const path = (event.path || event.requestContext?.path || '').split('?')[0]
  if (path.includes('/trial/quality-feedback')) {
    return { statusCode: 404, body: JSON.stringify({ error: { code: 'not_found' } }) }
  }
  return main(event)
}
