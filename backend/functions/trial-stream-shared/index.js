'use strict'

if (process.env.TRIAL_STORE !== 'cloudbase' || !process.env.CLOUDBASE_ENV_ID || !process.env.CLOUDBASE_APIKEY) {
  throw new Error('The translation worker requires an explicit CloudBase ledger and worker credential')
}
process.env.PORT = '9000'
require('./server')
